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
    @Published private(set) var handoffFolder: URL?
    @Published private(set) var handoffOffer: PlaybackOffer?
    @Published private(set) var handoffStatus = ""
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
    private let handoff: PlaybackHandoffStore
    private let deviceName: String
    private var handoffAccess: URL?
    private var handoffYielded = false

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
        let deviceID = defaults.string(forKey: "deviceID") ?? UUID().uuidString
        defaults.set(deviceID, forKey: "deviceID")
        deviceName = Host.current().localizedName ?? Host.current().name ?? "Mac"
        handoff = PlaybackHandoffStore(folder: Self.handoffFolder(), deviceID: deviceID)
        restoreHandoffFolder()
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
        watcher = FolderWatcher { [weak self] paths, lost in
            guard let self else { return }
            self.onFilesChanged?(paths)
            self.rescan(changed: lost ? nil : paths)
        }
        watcher?.watch(roots.map(\.path))
        rescan()
    }

    /// `changed`: directories reported by FSEvents; nil rescans every root.
    func rescan(changed: [String]? = nil) {
        guard let changed else { return scanner.scan(roots: roots) }
        var dirs: [(dir: String, root: String)] = []
        for d in changed {
            let dir = URL(fileURLWithPath: d).standardizedFileURL
            guard let root = root(containing: dir) else { return scanner.scan(roots: roots) }
            dirs.append((dir.path, root.path))
        }
        scanner.scan(directories: dirs)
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

    func publishHandoff() {
        if handoff.wasClaimed() {
            handoffYielded = true
            if player.isPlaying { player.playPause() }
            handoffStatus = "Continued on another device"
        } else if handoffYielded, player.isPlaying {
            handoffYielded = false
        }
        guard !handoffYielded, !player.queue.isEmpty, let index = player.index else {
            handoffOffer = handoff.incoming()
            return
        }
        let tracks = player.queue.enumerated().map { i, url in
            let meta = i == index ? player.current : metadata.cached(url.path)
            let root = root(containing: url)
            return HandoffTrack(path: url.path, relativePath: root.flatMap { PlaybackHandoff.relativePath(of: url, root: $0) },
                                rootName: root?.lastPathComponent, artist: meta?.artist ?? meta?.albumArtist,
                                album: meta?.album, title: meta?.title,
                                duration: meta?.duration ?? (i == index ? player.clock.duration : 0))
        }
        try? handoff.publish(name: deviceName, playing: player.isPlaying, index: index, time: player.position, tracks: tracks)
        handoffOffer = handoff.incoming()
    }

    func handOff() {
        guard !player.queue.isEmpty else { handoffStatus = "Nothing to hand off"; return }
        publishHandoff()
        handoffYielded = true
        if player.isPlaying { player.playPause() }
        handoffStatus = "Handed off"
    }

    func continueHere() {
        guard let offer = handoff.incoming() else { handoffStatus = "Nothing to continue"; return }
        let roots = roots.map { HandoffRoot(name: $0.lastPathComponent, url: $0) }
        let rows = library.searchRows()
        guard let resolved = PlaybackHandoff.resolveQueue(offer, now: Date(), roots: roots, lookup: { artist, album, title in
            Self.match(rows, artist: artist, album: album, title: title)
        }) else {
            handoffStatus = "That track is not in this library"
            return
        }
        try? handoff.claim(offer)
        player.play(resolved.urls, startAt: resolved.index, at: resolved.time)
        handoffOffer = nil
        handoffStatus = "Continued from \(offer.deviceName)"
    }

    func setHandoffFolder(_ url: URL?) {
        handoffAccess?.stopAccessingSecurityScopedResource()
        handoffAccess = nil
        guard let url else {
            handoffFolder = nil
            defaults.removeObject(forKey: "handoffBookmark")
            handoff.setSharedFolder(nil)
            handoffStatus = ""
            return
        }
        guard url.startAccessingSecurityScopedResource() else { handoffStatus = "No access to that folder"; return }
        handoffAccess = url
        if let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(data, forKey: "handoffBookmark")
        }
        handoffFolder = url
        handoff.setSharedFolder(url)
        handoffStatus = ""
        publishHandoff()
    }

    private func restoreHandoffFolder() {
        guard let data = defaults.data(forKey: "handoffBookmark") else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) else { return }
        if url.startAccessingSecurityScopedResource() { handoffAccess = url }
        if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(fresh, forKey: "handoffBookmark")
        }
        handoffFolder = url
        handoff.setSharedFolder(url)
    }

    private static func handoffFolder() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kveikur/handoff", isDirectory: true)
    }

    private static func match(_ rows: [SearchRow], artist: String, album: String?, title: String) -> URL? {
        func key(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .lowercased()
        }
        let artistKey = key(artist)
        let titleKey = key(title)
        let albumKey = album.map(key)
        return rows.first {
            key($0.artist ?? "") == artistKey && key($0.title ?? "") == titleKey && (albumKey == nil || key($0.album ?? "") == albumKey)
        }.map { URL(fileURLWithPath: $0.path) }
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
