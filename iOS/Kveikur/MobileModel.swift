import Combine
import KveikurCore
import SwiftUI
import UIKit

/// A folder the app may read: the app's own Documents ("On My iPhone") or one picked in Files.
struct LibraryRoot: Identifiable, Hashable {
    var url: URL
    var name: String
    var bookmark: Data?

    var id: String { url.path }
    var isLocal: Bool { bookmark == nil }
}

struct FolderItem: Identifiable, Hashable {
    var url: URL
    var isFolder: Bool
    var inCloud = false

    var id: String { url.path }
    var name: String { isFolder ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent }
}

@MainActor
final class MobileModel: ObservableObject {
    let library: LibraryStore
    let metadata: MetadataStore
    let player: PlayerController
    let sharedState: SharedStateController
    let lyrics: LyricsService
    private let sharedLibrary: SharedLibrary
    let scrobbler: ScrobbleController

    @Published private(set) var roots: [LibraryRoot] = []
    @Published var lyricsAutoFetch: Bool { didSet { defaults.set(lyricsAutoFetch, forKey: "lyricsAutoFetch") } }
    @Published var lyricsNetEase: Bool { didSet { defaults.set(lyricsNetEase, forKey: "lyricsNetEase") } }
    @Published var message: String?
    /// Bumped when another device shared new tags, so visible rows look again.
    @Published private(set) var tagsVersion = 0

    private let defaults = UserDefaults.standard
    private var accessing: [URL] = []
    private var bag: Set<AnyCancellable> = []
    private var lastSaved: Data?
    private(set) var handoff: HandoffController!
    private(set) var sync: DeviceSync!

    init() {
        let store = (try? LibraryStore())
            ?? (try! LibraryStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("kveikur-\(UUID()).sqlite")))
        library = store
        let sharedLibrary = SharedLibrary(deviceID: SharedStateController.deviceID())
        self.sharedLibrary = sharedLibrary
        metadata = MetadataStore(library: store, shared: sharedLibrary)
        lyrics = LyricsService(shared: sharedLibrary)
        player = PlayerController(metadata: metadata)
        scrobbler = ScrobbleController(player: player, metadata: metadata)
        lyricsAutoFetch = defaults.object(forKey: "lyricsAutoFetch") as? Bool ?? true
        lyricsNetEase = defaults.object(forKey: "lyricsNetEase") as? Bool ?? true
        scrobbler.openURL = { UIApplication.shared.open($0) }
        let shared = SharedStateController(library: store, playlists: nil)
        sharedState = shared
        scrobbler.onListen = { m, at, listened in shared.record(m, at: at, listened: listened) }
        scrobbler.onImport = { plays in await Task.detached { store.importPlays(plays) }.value }
        let info = Bundle.main.infoDictionary ?? [:]
        scrobbler.adoptLastFM(key: info["KveikurLastFMKey"] as? String ?? "", secret: info["KveikurLastFMSecret"] as? String ?? "",
                              session: info["KveikurLastFMSession"] as? String ?? "", user: info["KveikurLastFMUser"] as? String ?? "")
        loadRoots()
        restore()
        handoff = HandoffController(player: player, metadata: metadata, deviceName: UIDevice.current.name,
                                    roots: { [weak self] in self?.roots.map { HandoffRoot(name: $0.name, url: $0.url) } ?? [] },
                                    rows: { store.searchRows() })
        sync = DeviceSync(handoff: handoff, sharedState: shared, library: sharedLibrary,
                          roots: { [weak self] in self?.roots.filter { !$0.isLocal }.map(\.url) ?? [] })
        sync.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
        sync.$folder.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refreshSharedLibrary() }.store(in: &bag)
        let saver = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.save()
                self?.sharedState.refresh()
                if self?.sharedLibrary.isIncomplete == true { self?.refreshSharedLibrary() }
            }
        }
        saver.tolerance = 5
    }

    func refreshSharedLibrary() {
        let shared = sharedLibrary
        Task.detached(priority: .utility) { [weak self] in
            if shared.refresh() { await MainActor.run { self?.tagsVersion += 1 } }
        }
    }

    // MARK: Roots

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    private func loadRoots() {
        var list = [LibraryRoot(url: Self.documents, name: "On My iPhone")]
        var fresh: [Data] = []
        for data in defaults.array(forKey: "rootBookmarks") as? [Data] ?? [] {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { continue }
            if url.startAccessingSecurityScopedResource() { accessing.append(url) }
            let bm = stale ? ((try? url.bookmarkData()) ?? data) : data
            fresh.append(bm)
            list.append(LibraryRoot(url: url, name: url.lastPathComponent, bookmark: bm))
        }
        defaults.set(fresh, forKey: "rootBookmarks")
        roots = list
    }

    func addRoot(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else {
            message = "No access to \(url.lastPathComponent)"
            return
        }
        accessing.append(url)
        guard !roots.contains(where: { $0.url.standardizedFileURL == url.standardizedFileURL }),
              let bm = try? url.bookmarkData() else { return }
        roots.append(LibraryRoot(url: url, name: url.lastPathComponent, bookmark: bm))
        persistRoots()
    }

    func removeRoot(_ root: LibraryRoot) {
        guard !root.isLocal else { return }
        roots.removeAll { $0.id == root.id }
        if let i = accessing.firstIndex(of: root.url) {
            accessing[i].stopAccessingSecurityScopedResource()
            accessing.remove(at: i)
        }
        persistRoots()
    }

    private func persistRoots() {
        defaults.set(roots.compactMap(\.bookmark), forKey: "rootBookmarks")
    }

    // MARK: Listing

    nonisolated static func list(_ folder: URL) -> [FolderItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .ubiquitousItemDownloadingStatusKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])) ?? []
        var items: [FolderItem] = []
        for u in urls {
            let v = try? u.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true {
                items.append(FolderItem(url: u, isFolder: true))
            } else if AudioFiles.isAudio(u) {
                let status = v?.ubiquitousItemDownloadingStatus
                items.append(FolderItem(url: u, isFolder: false, inCloud: status != nil && status != .current))
            }
        }
        return items.sorted { a, b in
            a.isFolder != b.isFolder ? a.isFolder : a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
        }
    }

    /// Tracks under `folder`, depth first in name order.
    nonisolated static func tracks(under folder: URL) -> [URL] {
        list(folder).flatMap { $0.isFolder ? tracks(under: $0.url) : [$0.url] }
    }

    func play(_ items: [FolderItem], from item: FolderItem) {
        let tracks = items.filter { !$0.isFolder }
        guard let i = tracks.firstIndex(of: item) else { return }
        download(tracks.map(\.url))
        player.play(tracks.map(\.url), startAt: i)
    }

    func playFolder(_ folder: URL, shuffle: Bool) {
        Task {
            let urls = await Task.detached { Self.tracks(under: folder) }.value
            guard !urls.isEmpty else { message = "No tracks in \(folder.lastPathComponent)"; return }
            download(urls)
            player.shuffle = shuffle
            player.play(urls, startAt: shuffle ? Int.random(in: urls.indices) : 0)
        }
    }

    func enqueue(_ item: FolderItem, next: Bool) {
        Task {
            let urls = item.isFolder ? await Task.detached { Self.tracks(under: item.url) }.value : [item.url]
            download(urls)
            if next { player.playNext(urls) } else { player.enqueue(urls) }
            message = next ? "Playing next" : "Added to queue"
        }
    }

    /// Asks iCloud Drive to fetch files that are only placeholders.
    func download(_ urls: [URL]) {
        for u in urls.prefix(50) {
            let status = (try? u.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus
            if let s = status, s != .current { try? FileManager.default.startDownloadingUbiquitousItem(at: u) }
        }
    }

    func lyricsProviders() -> [LyricsProvider] { lyricsNetEase ? [LRCLibProvider(), NetEaseProvider()] : [LRCLibProvider()] }

    // MARK: State

    /// The app container moves between installs and updates, so Documents paths are saved relative to it.
    private static let documentsToken = "@documents"

    func save() {
        var s = player.snapshot()
        let docs = Self.documents.standardizedFileURL.path
        s.queue = s.queue.map { $0.hasPrefix(docs + "/") ? Self.documentsToken + $0.dropFirst(docs.count) : $0 }
        if let data = try? JSONEncoder().encode(s), data != lastSaved {
            defaults.set(data, forKey: "playerState")
            lastSaved = data
        }
        handoff.sync()
    }

    private func restore() {
        guard let data = defaults.data(forKey: "playerState"),
              var s = try? JSONDecoder().decode(PlayerSnapshot.self, from: data) else { return }
        let docs = Self.documents.standardizedFileURL.path
        s.queue = s.queue.map { $0.hasPrefix(Self.documentsToken) ? docs + $0.dropFirst(Self.documentsToken.count) : $0 }
        player.restore(s)
    }
}
