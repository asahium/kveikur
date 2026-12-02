import AppKit
import Combine
import KveikurCore

@MainActor
final class AppModel: ObservableObject {
    let library: LibraryStore
    let metadata: MetadataStore
    let scanner: LibraryScanner
    let player: PlayerController
    let playlists: PlaylistStore
    let lyrics = LyricsService()
    let scrobbler: ScrobbleController
    let updater = Updater()

    @Published private(set) var roots: [URL]
    @Published private(set) var scanStatus = ""
    /// Bumped after each recorded play so the statistics window and smart playlists refresh.
    @Published private(set) var historyVersion = 0
    @Published var showTagTitles: Bool { didSet { defaults.set(showTagTitles, forKey: "showTagTitles") } }
    @Published var lyricsAutoFetch: Bool { didSet { defaults.set(lyricsAutoFetch, forKey: "lyricsAutoFetch") } }
    @Published var geniusToken: String { didSet { defaults.set(geniusToken, forKey: "geniusToken") } }
    @Published var lyricsNetEase: Bool { didSet { defaults.set(lyricsNetEase, forKey: "lyricsNetEase") } }
    @Published var saveLyricsSidecar: Bool {
        didSet { defaults.set(saveLyricsSidecar, forKey: "saveLyricsSidecar"); lyrics.saveSidecar = saveLyricsSidecar }
    }
    @Published var playlistsFolder: URL {
        didSet { defaults.set(playlistsFolder.path, forKey: "playlistsFolder"); playlists.folder = playlistsFolder }
    }

    /// Fired with changed directory paths (FSEvents) so the browser can refresh listings.
    var onFilesChanged: (([String]) -> Void)?
    var onLibraryIndexed: (() -> Void)?

    private let defaults = UserDefaults.standard
    private var watcher: FolderWatcher?
    private var control: ControlServer?

    init() {
        let store: LibraryStore
        do {
            store = try LibraryStore()
        } catch {
            NSLog("Kveikur: library database unavailable (\(error)), using a temporary one")
            store = try! LibraryStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("kveikur-\(UUID()).sqlite"))
        }
        library = store
        metadata = MetadataStore(library: store)
        scanner = LibraryScanner(store: store)
        player = PlayerController(metadata: metadata)
        scrobbler = ScrobbleController(player: player, metadata: metadata)
        scrobbler.openURL = { NSWorkspace.shared.open($0) }
        roots = (defaults.stringArray(forKey: "libraryRoots") ?? []).map { URL(fileURLWithPath: $0) }
        showTagTitles = defaults.object(forKey: "showTagTitles") as? Bool ?? true
        lyricsAutoFetch = defaults.object(forKey: "lyricsAutoFetch") as? Bool ?? true
        geniusToken = defaults.string(forKey: "geniusToken") ?? ""
        lyricsNetEase = defaults.object(forKey: "lyricsNetEase") as? Bool ?? true
        saveLyricsSidecar = defaults.bool(forKey: "saveLyricsSidecar")
        let pl = defaults.string(forKey: "playlistsFolder").map { URL(fileURLWithPath: $0) } ?? PlaylistStore.defaultFolder()
        playlistsFolder = pl
        playlists = PlaylistStore(folder: pl)
        lyrics.saveSidecar = saveLyricsSidecar
        scrobbler.onListen = { [weak self] m, at in
            store.recordPlay(m, at: at)
            self?.historyVersion += 1
        }
        scrobbler.onImport = { [weak self] plays in
            let n = await Task.detached { store.importPlays(plays) }.value
            if n > 0 { self?.historyVersion += 1 }
            return n
        }

        scanner.onProgress = { [weak self] p in
            self?.scanStatus = p.running ? "Indexing \(p.processed)/\(p.total)" : ""
        }
        scanner.onFinished = { [weak self] in self?.onLibraryIndexed?() }
        watcher = FolderWatcher { [weak self] paths in
            guard let self else { return }
            self.onFilesChanged?(paths)
            self.rescan()
        }
        watcher?.watch(roots.map(\.path))
        rescan()
        startControl()
    }

    private func startControl() {
        let server = ControlServer { [weak self] request in
            guard let self else { return .failure(request.id, "Kveikur is not running") }
            return DispatchQueue.main.sync { self.control(request) }
        }
        do {
            try server.start()
            control = server
        } catch {
            NSLog("Kveikur: control socket unavailable (\(error))")
        }
    }

    func control(_ request: ControlRequest) -> ControlResponse {
        switch request.command {
        case "status", "now-playing":
            return status(request.id)
        case "play":
            if !player.isPlaying { player.playPause() }
            return status(request.id, text: player.isPlaying ? "playing" : "nothing queued")
        case "pause":
            if player.isPlaying { player.playPause() }
            return status(request.id, text: "paused")
        case "next":
            player.next()
            return status(request.id, text: "next")
        case "previous":
            player.previous()
            return status(request.id, text: "previous")
        case "queue":
            let tracks = player.queue.map { track($0) }
            return ControlResponse(id: request.id, ok: true, text: tracks.map(Self.line).joined(separator: "\n"), tracks: tracks)
        case "search":
            let query = request.argument?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !query.isEmpty else { return .failure(request.id, "missing query") }
            let rows = library.searchRows()
            let hits = FuzzyIndex(items: rows) { [$0.artist, $0.album, $0.title, $0.path].compactMap { $0 }.joined(separator: " ") }
                .search(query, limit: 20)
            let tracks = hits.map { ControlTrack(path: $0.item.path, title: $0.item.title, artist: $0.item.artist, album: $0.item.album) }
            return ControlResponse(id: request.id, ok: true, text: tracks.map(Self.line).joined(separator: "\n"), tracks: tracks)
        case "play-album":
            let name = request.argument?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { return .failure(request.id, "missing album") }
            let rows = library.searchRows().filter { Self.same($0.album, name) }.sorted { $0.path < $1.path }
            guard !rows.isEmpty else { return .failure(request.id, "album not found") }
            player.play(rows.map { URL(fileURLWithPath: $0.path) })
            return status(request.id, text: "playing \(rows[0].album ?? name)")
        case "like":
            guard request.argument == nil || request.argument == "current" else { return .failure(request.id, "like current") }
            guard let current = player.current, let artist = current.artist ?? current.albumArtist, let title = current.title else {
                return .failure(request.id, "nothing playing")
            }
            let id = ControlLikes.trackID(artist: artist, album: current.album, title: title)
            do {
                try ControlLikes.like(trackID: id, folder: ControlLikes.stateFolder())
            } catch {
                return .failure(request.id, error.localizedDescription)
            }
            return ControlResponse(id: request.id, ok: true, text: "liked \(Self.line(track(current.url)))")
        default:
            return .failure(request.id, "unknown command")
        }
    }

    private func status(_ id: String, text: String? = nil) -> ControlResponse {
        let track = player.currentURL.map(self.track)
        let line = [player.isPlaying ? "playing" : "paused", track.map(Self.line)].compactMap { $0 }.joined(separator: " ")
        return ControlResponse(id: id, ok: true, text: text ?? line, playing: player.isPlaying,
                               position: player.position, duration: player.clock.duration, track: track)
    }

    private func track(_ url: URL) -> ControlTrack {
        let meta = url == player.currentURL ? player.current : metadata.cached(url.path)
        return ControlTrack(path: url.path, title: meta?.title, artist: meta?.artist, album: meta?.album)
    }

    private static func line(_ track: ControlTrack) -> String {
        let name = [track.artist, track.title].compactMap { $0 }.joined(separator: " - ")
        return name.isEmpty ? track.path : "\(name)  \(track.path)"
    }

    private static func same(_ album: String?, _ query: String) -> Bool {
        guard let album else { return false }
        func key(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased()
        }
        return key(album) == key(query)
    }

    func rescan() {
        scanner.scan(roots: roots)
    }

    func addRoot(_ url: URL) {
        let u = url.standardizedFileURL
        guard !roots.contains(u) else { return }
        roots.append(u)
        persistRoots()
    }

    func removeRoot(_ url: URL) {
        roots.removeAll { $0 == url }
        library.removeRoot(url.path)
        persistRoots()
    }

    private func persistRoots() {
        defaults.set(roots.map(\.path), forKey: "libraryRoots")
        watcher?.watch(roots.map(\.path))
        rescan()
    }

    func root(containing url: URL) -> URL? {
        let p = url.standardizedFileURL.path
        return roots.first { p == $0.path || p.hasPrefix($0.path + "/") }
    }

    func lyricsProviders() -> [LyricsProvider] {
        var p: [LyricsProvider] = [LRCLibProvider()]
        if lyricsNetEase { p.append(NetEaseProvider()) }
        if !geniusToken.isEmpty { p.append(GeniusProvider(token: geniusToken)) }
        return p
    }

    func chooseFolder(title: String, then: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let u = panel.url { then(u) }
    }
}
