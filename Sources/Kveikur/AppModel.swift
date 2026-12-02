import AppKit
import Combine
import KveikurCore
import SystemConfiguration

@MainActor
final class AppModel: ObservableObject {
    let library: LibraryStore
    let metadata: MetadataStore
    let scanner: LibraryScanner
    let player: PlayerController
    let playlists: PlaylistStore
    let sharedState: SharedStateController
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
    private(set) var handoff: HandoffController!
    private var bag: Set<AnyCancellable> = []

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
        let shared = SharedStateController(library: store, playlists: playlists)
        sharedState = shared
        lyrics.saveSidecar = saveLyricsSidecar
        scrobbler.onListen = { m, at, listened in shared.record(m, at: at, listened: listened) }
        scrobbler.onImport = { [weak self] plays in
            let n = await Task.detached { store.importPlays(plays) }.value
            if n > 0 { self?.historyVersion += 1 }
            return n
        }
        shared.onHistoryChanged = { [weak self] in self?.historyVersion += 1 }
        shared.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)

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
        handoff = HandoffController(player: player, metadata: metadata,
                                    deviceName: SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac",
                                    roots: { [weak self] in self?.roots.map { HandoffRoot(name: $0.lastPathComponent, url: $0) } ?? [] },
                                    rows: { store.searchRows() })
        handoff.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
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
