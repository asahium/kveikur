import Foundation

/// Likes, album ratings, playlists and listening history for one device, optionally synced through a folder.
/// Disk and database work runs off the main thread; with nothing new in the folder a refresh is a stat per file.
@MainActor
public final class SharedStateController: ObservableObject {
    @Published public private(set) var folder: URL?
    /// Bumped when likes, ratings or playlists change, here or on another device.
    @Published public private(set) var version = 0
    /// A play was recorded or imported (statistics, smart lists).
    public var onHistoryChanged: (() -> Void)?

    public let store: UserStateStore
    private let library: LibraryStore
    private let playlists: PlaylistStore?
    private var refreshing = false
    private var pendingForce = false

    public init(library: LibraryStore, playlists: PlaylistStore?, defaults: UserDefaults = .standard,
                folder stateFolder: URL = UserStateStore.defaultFolder()) {
        self.library = library
        self.playlists = playlists
        store = UserStateStore(folder: stateFolder, deviceID: Self.deviceID(defaults))
        refresh(force: true)
    }

    /// Names this device's files in the sync folder.
    nonisolated public static func deviceID(_ defaults: UserDefaults = .standard) -> String {
        let id = defaults.string(forKey: "deviceID") ?? UUID().uuidString
        defaults.set(id, forKey: "deviceID")
        return id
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

    /// Set by `DeviceSync`; nil keeps likes, ratings and history on this device only.
    public func setFolder(_ url: URL?) {
        folder = url
        try? store.setSharedFolder(url)
        if url != nil { refresh(force: true) }
    }
}
