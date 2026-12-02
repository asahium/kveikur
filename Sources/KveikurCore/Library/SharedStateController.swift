import Foundation

/// Likes, album ratings, playlists and listening history for one device, optionally synced through a folder.
/// Disk and database work runs off the main thread; with nothing new in the folder a refresh is a stat per file.
@MainActor
public final class SharedStateController: ObservableObject {
    @Published public private(set) var folder: URL?
    @Published public private(set) var status = ""
    /// Bumped when likes, ratings or playlists change, here or on another device.
    @Published public private(set) var version = 0
    /// A play was recorded or imported (statistics, smart lists).
    public var onHistoryChanged: (() -> Void)?

    public let store: UserStateStore
    private let library: LibraryStore
    private let playlists: PlaylistStore?
    private let defaults: UserDefaults
    private var access: URL?
    private var refreshing = false
    private var pendingForce = false

    private static let bookmarkKey = "sharedStateBookmark"

    public init(library: LibraryStore, playlists: PlaylistStore?, defaults: UserDefaults = .standard,
                folder stateFolder: URL = UserStateStore.defaultFolder()) {
        self.library = library
        self.playlists = playlists
        self.defaults = defaults
        let deviceID = defaults.string(forKey: "deviceID") ?? UUID().uuidString
        defaults.set(deviceID, forKey: "deviceID")
        store = UserStateStore(folder: stateFolder, deviceID: deviceID)
        restoreFolder()
        refresh(force: true)
    }

    // MARK: Reading

    public func isLiked(_ m: TrackMetadata?) -> Bool {
        guard let id = m.flatMap(TrackIdentity.trackID) else { return false }
        return store.snapshot().isLiked(trackID: id)
    }

    public func albumRating(_ m: TrackMetadata?) -> Int? {
        guard let id = m.flatMap(TrackIdentity.albumID) else { return nil }
        return store.snapshot().albumRating(for: id)
    }

    // MARK: Changes

    /// A play crossed the scrobble threshold. Untagged tracks stay in local history; only tagged ones are shared.
    public func record(_ m: TrackMetadata, at: Date, listened: TimeInterval) {
        let library = library, store = store
        Task.detached(priority: .utility) {
            if let id = TrackIdentity.trackID(m) {
                let event = PlaybackEvent(trackID: id, startedAt: at, listenedDuration: listened, deviceID: store.deviceID)
                library.recordPlay(m, event: event)
                try? store.append(event)
            } else {
                library.recordPlay(m, at: at)
            }
            await MainActor.run { self.onHistoryChanged?() }
        }
    }

    public func toggleLike(_ m: TrackMetadata) {
        guard let id = TrackIdentity.trackID(m) else { return }
        try? store.setLiked(!store.snapshot().isLiked(trackID: id), trackID: id)
        version += 1
    }

    public func setAlbumRating(_ rating: Int?, for m: TrackMetadata) {
        guard let id = TrackIdentity.albumID(m) else { return }
        try? store.setAlbumRating(rating, albumID: id)
        version += 1
    }

    public func publishPlaylist(_ url: URL) {
        guard let playlists else { return }
        let library = library
        let shared = playlists.shared(playlists.revision(of: url, updatedAt: Date())) {
            library.track(path: $0.path).flatMap(TrackIdentity.trackID)
        }
        try? store.setPlaylist(shared)
        version += 1
    }

    /// Picks up other devices' changes. `force` imports even when the folder looks unchanged (launch, new folder).
    public func refresh(force: Bool = false) {
        guard !refreshing else { pendingForce = pendingForce || force; return }
        refreshing = true
        let store = store, library = library, playlists = playlists
        Task.detached(priority: .utility) {
            let changed = store.refresh() || force
            let imported = changed ? Self.importShared(store: store, library: library, playlists: playlists) : 0
            await MainActor.run {
                self.refreshing = false
                if changed { self.version += 1 }
                if imported > 0 { self.onHistoryChanged?() }
                if self.pendingForce {
                    self.pendingForce = false
                    self.refresh(force: true)
                }
            }
        }
    }

    nonisolated private static func importShared(store: UserStateStore, library: LibraryStore, playlists: PlaylistStore?) -> Int {
        let state = store.snapshot()
        let imported = library.importPlaybackEvents(state.history, excludingDevice: store.deviceID)
        if let playlists, !state.playlists.isEmpty {
            let index = library.trackIndex()
            for p in state.playlists.values { playlists.apply(p, resolving: index.metadata(for:)) }
        }
        return imported
    }

    // MARK: Folder

    public func setFolder(_ url: URL?) {
        access?.stopAccessingSecurityScopedResource()
        access = nil
        guard let url else {
            folder = nil
            defaults.removeObject(forKey: Self.bookmarkKey)
            try? store.setSharedFolder(nil)
            status = "Shared state sync is off"
            return
        }
        guard url.startAccessingSecurityScopedResource() else {
            status = "Kveikur could not access that folder"
            return
        }
        if let bookmark = try? url.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(bookmark, forKey: Self.bookmarkKey)
        }
        try? store.setSharedFolder(url)
        folder = url
        access = url
        status = "Shared state folder connected"
        refresh(force: true)
    }

    private func restoreFolder() {
        guard let bookmark = defaults.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: Self.resolveOptions, relativeTo: nil,
                                 bookmarkDataIsStale: &stale), url.startAccessingSecurityScopedResource() else {
            status = "Choose the shared state folder again"
            return
        }
        if stale, let fresh = try? url.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(fresh, forKey: Self.bookmarkKey)
        }
        try? store.setSharedFolder(url)
        folder = url
        access = url
    }

    #if os(macOS)
    private static let bookmarkOptions: URL.BookmarkCreationOptions = .withSecurityScope
    private static let resolveOptions: URL.BookmarkResolutionOptions = .withSecurityScope
    #else
    private static let bookmarkOptions: URL.BookmarkCreationOptions = []
    private static let resolveOptions: URL.BookmarkResolutionOptions = []
    #endif
}
