import Combine
import Foundation

/// Playback handoff for one device: publishes the queue to the shared folder, offers other devices' queues,
/// and pauses here when another device takes over. Idle with no folder; while one is set, the only periodic
/// disk access is a stat of the claim files while playing.
@MainActor
public final class HandoffController: ObservableObject {
    @Published public private(set) var folder: URL?
    @Published public private(set) var offer: PlaybackOffer?
    @Published public private(set) var status = ""

    private let store: PlaybackHandoffStore
    private let player: PlayerController
    private let metadata: MetadataStore
    private let deviceName: String
    private let defaults: UserDefaults
    private let roots: () -> [HandoffRoot]
    private let rows: () -> [SearchRow]
    private var access: URL?
    private var yielded = false
    private var playingSince: Date?
    private var lastLocalPlay = Date.distantPast
    private var bag: Set<AnyCancellable> = []

    private static let bookmarkKey = "handoffBookmark"

    public init(player: PlayerController, metadata: MetadataStore, deviceName: String, defaults: UserDefaults = .standard,
                roots: @escaping () -> [HandoffRoot], rows: @escaping () -> [SearchRow]) {
        self.player = player
        self.metadata = metadata
        self.deviceName = deviceName
        self.defaults = defaults
        self.roots = roots
        self.rows = rows
        let deviceID = defaults.string(forKey: "deviceID") ?? UUID().uuidString
        defaults.set(deviceID, forKey: "deviceID")
        store = PlaybackHandoffStore(deviceID: deviceID)
        restoreFolder()
        // Play, pause, skip and new queues are published right away; plain playback is predicted by the receiver.
        Publishers.Merge3(player.$isPlaying.map { _ in () }, player.$index.map { _ in () }, player.$queue.map { _ in () })
            .dropFirst(3)
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.sync() }
            .store(in: &bag)
    }

    /// Call on the app's save tick and on activation (`lookForOffers`).
    public func sync(now: Date = Date(), lookForOffers: Bool = false) {
        guard folder != nil else { return }
        if player.isPlaying {
            let since = playingSince ?? now
            playingSince = since
            if let claim = store.claimOfMine(), Self.shouldYield(to: claim, playingSince: since) {
                yield(to: claim)
                return
            }
            if yielded { yielded = false; status = "" }
            lastLocalPlay = now
        } else {
            playingSince = nil
        }
        if !yielded { publish(now: now, force: false) }
        if lookForOffers || offer != nil { offer = store.incoming(now: now, after: lastLocalPlay) }
    }

    /// A claim made before playback (re)started here is history, not a request to stop.
    nonisolated public static func shouldYield(to claim: HandoffClaim, playingSince: Date) -> Bool {
        claim.at > playingSince
    }

    public func handOff() {
        guard folder != nil else { status = "Choose a shared folder first"; return }
        guard !player.queue.isEmpty else { status = "Nothing to hand off"; return }
        if player.isPlaying { player.playPause() }
        playingSince = nil
        publish(now: Date(), force: true)
        yielded = true
        status = "Handed off"
    }

    /// `missing`: status when the current track is not on this device.
    public func continueHere(missing: String) {
        guard folder != nil, let offer = store.incoming(after: .distantPast) else {
            status = "Nothing to continue"
            self.offer = nil
            return
        }
        let lookup = PlaybackHandoff.tagLookup(rows())
        guard let resolved = PlaybackHandoff.resolveQueue(offer, now: Date(), roots: roots(), lookup: lookup) else {
            status = missing
            return
        }
        try? store.claim(offer, name: deviceName)
        yielded = false
        player.play(resolved.urls, startAt: resolved.index, at: resolved.time)
        self.offer = nil
        status = "Continued from \(offer.deviceName)"
    }

    public func setFolder(_ url: URL?) {
        access?.stopAccessingSecurityScopedResource()
        access = nil
        status = ""
        guard let url else {
            folder = nil
            offer = nil
            defaults.removeObject(forKey: Self.bookmarkKey)
            store.setFolder(nil)
            return
        }
        guard url.startAccessingSecurityScopedResource() else { status = "No access to that folder"; return }
        access = url
        if let data = try? url.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(data, forKey: Self.bookmarkKey)
        }
        folder = url
        store.setFolder(url)
        sync(lookForOffers: true)
    }

    private func restoreFolder() {
        guard let data = defaults.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: Self.resolveOptions, relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else {
            status = "Choose the handoff folder again"
            return
        }
        if url.startAccessingSecurityScopedResource() { access = url }
        if stale, let fresh = try? url.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(fresh, forKey: Self.bookmarkKey)
        }
        folder = url
        store.setFolder(url)
    }

    private func yield(to claim: HandoffClaim) {
        yielded = true
        playingSince = nil
        if player.isPlaying { player.playPause() }
        status = "Continued on \(claim.byName)"
    }

    private func publish(now: Date, force: Bool) {
        guard !player.queue.isEmpty, let index = player.index else { return }
        let roots = roots()
        let tracks = player.queue.enumerated().map { i, url in
            let meta = i == index ? player.current : metadata.cached(url.path)
            let root = roots.first { PlaybackHandoff.relativePath(of: url, root: $0.url) != nil }
            return HandoffTrack(path: url.path, relativePath: root.flatMap { PlaybackHandoff.relativePath(of: url, root: $0.url) },
                                rootName: root?.name, artist: meta?.artist ?? meta?.albumArtist, album: meta?.album,
                                title: meta?.title, duration: meta?.duration ?? (i == index ? player.clock.duration : 0))
        }
        try? store.publish(name: deviceName, playing: player.isPlaying, index: index, time: player.position,
                           tracks: tracks, at: now, force: force)
    }

    #if os(macOS)
    private static let bookmarkOptions: URL.BookmarkCreationOptions = .withSecurityScope
    private static let resolveOptions: URL.BookmarkResolutionOptions = .withSecurityScope
    #else
    private static let bookmarkOptions: URL.BookmarkCreationOptions = []
    private static let resolveOptions: URL.BookmarkResolutionOptions = []
    #endif
}
