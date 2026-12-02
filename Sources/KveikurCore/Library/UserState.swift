import Foundation

public enum TrackIdentity {
    public static func trackID(artist: String, album: String?, title: String) -> String {
        [artist, album ?? "", title].map(normalize).joined(separator: "|")
    }

    public static func albumID(artist: String, album: String) -> String {
        [artist, album].map(normalize).joined(separator: "|")
    }

    public static func trackID(_ m: TrackMetadata) -> String? {
        guard let artist = m.artist ?? m.albumArtist, let title = m.title else { return nil }
        return trackID(artist: artist, album: m.album, title: title)
    }

    public static func albumID(_ m: TrackMetadata) -> String? {
        guard let artist = m.artist ?? m.albumArtist, let album = m.album else { return nil }
        return albumID(artist: artist, album: album)
    }

    /// The track ID without its album, for tracks filed under a different album on another device.
    static func looseID(_ trackID: String) -> String {
        let parts = trackID.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 3, let artist = parts.first, let title = parts.last else { return trackID }
        return "\(artist)||\(title)"
    }

    static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
    }
}

public struct PlaybackEvent: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var trackID: String
    public var startedAt: Date
    public var listenedDuration: TimeInterval
    public var deviceID: String

    public init(id: UUID = UUID(), trackID: String, startedAt: Date, listenedDuration: TimeInterval, deviceID: String) {
        self.id = id
        self.trackID = trackID
        self.startedAt = startedAt
        self.listenedDuration = listenedDuration
        self.deviceID = deviceID
    }

    public var isValid: Bool {
        !trackID.isEmpty && !deviceID.isEmpty && listenedDuration.isFinite && listenedDuration > 0
            && startedAt.timeIntervalSince1970.isFinite
    }

    static func ordered(_ a: PlaybackEvent, _ b: PlaybackEvent) -> Bool {
        a.startedAt == b.startedAt ? a.id.uuidString < b.id.uuidString : a.startedAt < b.startedAt
    }
}

public struct LikesState: Codable, Equatable, Sendable {
    public var added: [String: Date] = [:]
    public var removed: [String: Date] = [:]

    public init() {}

    public func isLiked(trackID: String) -> Bool {
        guard let addedAt = added[trackID] else { return false }
        return addedAt > (removed[trackID] ?? .distantPast)
    }

    public mutating func setLiked(_ liked: Bool, trackID: String, updatedAt: Date) {
        if liked {
            added[trackID] = max(added[trackID] ?? .distantPast, updatedAt)
        } else {
            removed[trackID] = max(removed[trackID] ?? .distantPast, updatedAt)
        }
    }

    public mutating func merge(_ other: LikesState) {
        for (key, date) in other.added { added[key] = max(added[key] ?? .distantPast, date) }
        for (key, date) in other.removed { removed[key] = max(removed[key] ?? .distantPast, date) }
    }

    public var likedIDs: Set<String> { Set(added.keys.filter(isLiked)) }
}

public struct AlbumRatingChange: Codable, Equatable, Sendable {
    public var rating: Int?
    public var updatedAt: Date

    public init(rating: Int?, updatedAt: Date) {
        self.rating = rating
        self.updatedAt = updatedAt
    }
}

public struct SharedPlaylist: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var trackIDs: [String]
    public var updatedAt: Date

    public init(id: String, name: String, trackIDs: [String], updatedAt: Date) {
        self.id = id
        self.name = name
        self.trackIDs = trackIDs
        self.updatedAt = updatedAt
    }
}

public struct PlaylistRevision: Equatable, Sendable {
    public var id: String
    public var name: String
    public var entries: [PlaylistEntry]
    public var updatedAt: Date
}

public struct UserState: Codable, Equatable, Sendable {
    public var likes = LikesState()
    public var ratings: [String: AlbumRatingChange] = [:]
    public var playlists: [String: SharedPlaylist] = [:]
    /// Sorted by start time.
    public var history: [PlaybackEvent] = []

    public init() {}

    public func isLiked(trackID: String) -> Bool { likes.isLiked(trackID: trackID) }

    public mutating func setLiked(_ liked: Bool, trackID: String, updatedAt: Date = Date()) {
        likes.setLiked(liked, trackID: trackID, updatedAt: updatedAt)
    }

    public func albumRating(for albumID: String) -> Int? { ratings[albumID]?.rating }

    public mutating func setAlbumRating(_ rating: Int?, albumID: String, updatedAt: Date = Date()) throws {
        if let rating, !(1...10).contains(rating) { throw UserStateError.invalidRating(rating) }
        ratings[albumID] = AlbumRatingChange(rating: rating, updatedAt: updatedAt)
    }

    public mutating func setPlaylist(_ playlist: SharedPlaylist) {
        playlists[playlist.id] = playlist
    }

    @discardableResult
    public mutating func append(_ event: PlaybackEvent) -> Bool {
        appendAll([event]) > 0
    }

    /// Adds events not seen yet, keeping the order; one pass over the history, not one per event.
    @discardableResult
    public mutating func appendAll(_ events: [PlaybackEvent]) -> Int {
        var seen = Set(history.map(\.id))
        let fresh = events.filter { $0.isValid && seen.insert($0.id).inserted }
        guard !fresh.isEmpty else { return 0 }
        let inOrder = history.last.map { last in fresh.allSatisfy { PlaybackEvent.ordered(last, $0) } } ?? true
        history += fresh
        if !inOrder || fresh.count > 1 { history.sort(by: PlaybackEvent.ordered) }
        return fresh.count
    }

    public mutating func merge(_ other: UserState) {
        likes.merge(other.likes)
        mergeRatings(other.ratings)
        mergePlaylists(other.playlists)
        appendAll(other.history)
    }

    mutating func mergeRatings(_ other: [String: AlbumRatingChange]) {
        for (key, value) in other {
            guard let current = ratings[key] else { ratings[key] = value; continue }
            if value.updatedAt > current.updatedAt || (value.updatedAt == current.updatedAt && (value.rating ?? 0) > (current.rating ?? 0)) {
                ratings[key] = value
            }
        }
    }

    mutating func mergePlaylists(_ other: [String: SharedPlaylist]) {
        func order(_ p: SharedPlaylist) -> String { p.name + "\u{0}" + p.trackIDs.joined(separator: "\u{0}") }
        for (key, value) in other {
            guard let current = playlists[key] else { playlists[key] = value; continue }
            if value.updatedAt > current.updatedAt || (value.updatedAt == current.updatedAt && order(value) > order(current)) {
                playlists[key] = value
            }
        }
    }
}

public enum UserStateError: Error, Equatable {
    case invalidRating(Int)
}

/// Likes, ratings, playlists and plays, kept in `folder` and mirrored to an optional shared folder.
///
/// Every device writes the merged likes, ratings and playlists, but history only into its own
/// `history-<device>-<year>.jsonl`, so no two devices write the same history file. `refresh()` costs one
/// stat per shared file when nothing changed; only files whose content changed are written.
public final class UserStateStore: @unchecked Sendable {
    public let folder: URL
    public let deviceID: String
    private let lock = NSRecursiveLock()
    private var state = UserState()
    private var sharedFolder: URL?
    /// Modification dates of the shared files as last read or written.
    private var seen: [String: Date] = [:]
    /// Last data written per file URL, so unchanged files are not rewritten.
    private var written: [URL: Data] = [:]
    private var loaded = false
    private var pushAll = false
    private let snapshotLock = NSLock()
    private var published = UserState()

    private static let likesFile = "likes.json", ratingsFile = "ratings.json", playlistsFile = "playlists.json"

    public static func defaultFolder() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kveikur/state", isDirectory: true)
    }

    /// Cheap: files are read on the first `refresh()`, which callers run off the main thread.
    public init(folder: URL = UserStateStore.defaultFolder(), deviceID: String, sharedFolder: URL? = nil) {
        self.folder = folder
        self.deviceID = deviceID
        self.sharedFolder = sharedFolder?.standardizedFileURL
    }

    /// The state as of the last load, refresh or change. Never touches the disk or waits for it.
    public func snapshot() -> UserState {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return published
    }

    /// Loads the local files on first use, then merges what other devices wrote since the last call.
    /// True when the state changed. With nothing new this is one stat per shared file.
    @discardableResult
    public func refresh() -> Bool {
        locked {
            var changed = false
            if !loaded {
                for name in SharedFolder.names(in: folder) {
                    if let data = load(name, from: folder, into: &state) { written[folder.appendingPathComponent(name)] = data }
                }
                loaded = true
                changed = true
            }
            guard let sharedFolder else { publish(); return changed }
            var incoming = UserState()
            var read = false
            for name in SharedFolder.names(in: sharedFolder) where Self.isStateFile(name) {
                let url = sharedFolder.appendingPathComponent(name)
                guard let modified = SharedFolder.modified(url), modified != seen[name] else { continue }
                if let data = load(name, from: sharedFolder, into: &incoming) {
                    seen[name] = modified
                    written[url] = data
                    read = true
                }
            }
            var files = Set<String>()
            if read {
                let before = state
                state.merge(incoming)
                changed = changed || state != before
                // Write back what the shared files lack (a conflicting write from another device lost it).
                files = Set([Self.likesFile, Self.ratingsFile, Self.playlistsFile] + historyFiles(for: incoming.history))
            }
            if pushAll {
                files.formUnion([Self.likesFile, Self.ratingsFile, Self.playlistsFile] + historyFiles(for: state.history))
                pushAll = false
            }
            persist(files, shared: true)
            publish()
            return changed
        }
    }

    /// Takes effect on the next `refresh()`, which also copies this device's state into the folder.
    public func setSharedFolder(_ url: URL?) throws {
        locked {
            sharedFolder = url?.standardizedFileURL == folder.standardizedFileURL ? nil : url?.standardizedFileURL
            seen = [:]
            written = written.filter { $0.key.deletingLastPathComponent() == folder }
            pushAll = sharedFolder != nil
        }
    }

    public func setLiked(_ liked: Bool, trackID: String, updatedAt: Date = Date()) throws {
        mutate([Self.likesFile]) { $0.setLiked(liked, trackID: trackID, updatedAt: updatedAt) }
    }

    public func setAlbumRating(_ rating: Int?, albumID: String, updatedAt: Date = Date()) throws {
        if let rating, !(1...10).contains(rating) { throw UserStateError.invalidRating(rating) }
        mutate([Self.ratingsFile]) { try? $0.setAlbumRating(rating, albumID: albumID, updatedAt: updatedAt) }
    }

    public func setPlaylist(_ playlist: SharedPlaylist) throws {
        mutate([Self.playlistsFile]) { $0.setPlaylist(playlist) }
    }

    public func append(_ event: PlaybackEvent) throws {
        mutate(Set(historyFiles(for: [event]))) { $0.append(event) }
    }

    public func merge(_ other: UserState) throws {
        mutate(Set([Self.likesFile, Self.ratingsFile, Self.playlistsFile] + historyFiles(for: other.history))) { $0.merge(other) }
    }

    private func mutate(_ files: Set<String>, _ body: (inout UserState) -> Void) {
        locked {
            refresh()
            body(&state)
            persist(files, shared: true)
            publish()
        }
    }

    private func publish() {
        snapshotLock.lock()
        published = state
        snapshotLock.unlock()
    }

    // MARK: Files

    private static func isStateFile(_ name: String) -> Bool {
        name == likesFile || name == ratingsFile || name == playlistsFile || (name.hasPrefix("history-") && name.hasSuffix(".jsonl"))
    }

    private static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private static func historyFile(device: String, year: Int) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        let safe = device.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
        return "history-\(safe)-\(year).jsonl"
    }

    private static func historyFile(_ event: PlaybackEvent) -> String {
        historyFile(device: event.deviceID, year: calendar.component(.year, from: event.startedAt))
    }

    private func historyFiles(for events: [PlaybackEvent]) -> [String] {
        Array(Set(events.map(Self.historyFile)))
    }

    /// Writes `files` locally, and to the shared folder except other devices' history.
    private func persist(_ files: Set<String>, shared: Bool) {
        for name in files {
            guard let data = encode(name) else { continue }
            write(data, to: folder.appendingPathComponent(name))
            if shared, isOwn(name), let sharedFolder {
                let url = sharedFolder.appendingPathComponent(name)
                if write(data, to: url) || seen[name] == nil { seen[name] = SharedFolder.modified(url) }
            }
        }
    }

    @discardableResult
    private func write(_ data: Data, to url: URL) -> Bool {
        guard written[url] != data else { return false }
        do {
            try SharedFolder.write(data, to: url)
            written[url] = data
            return true
        } catch {
            return false
        }
    }

    private func encode(_ name: String) -> Data? {
        switch name {
        case Self.likesFile: return try? Self.encoder.encode(state.likes)
        case Self.ratingsFile: return try? Self.encoder.encode(state.ratings)
        case Self.playlistsFile: return try? Self.encoder.encode(state.playlists)
        default:
            var data = Data()
            for event in state.history where Self.historyFile(event) == name {
                guard let line = try? Self.encoder.encode(event) else { continue }
                data.append(line)
                data.append(0x0A)
            }
            return data
        }
    }

    /// Shared likes, ratings and playlists, or this device's own history.
    private func isOwn(_ name: String) -> Bool {
        guard name.hasPrefix("history-") else { return true }
        let prefix = String(Self.historyFile(device: deviceID, year: 0).dropLast("0.jsonl".count))
        return name.hasPrefix(prefix) && name.hasSuffix(".jsonl") && Int(name.dropFirst(prefix.count).dropLast(".jsonl".count)) != nil
    }

    /// Decodes one file into `target`; nil when it could not be read yet.
    @discardableResult
    private func load(_ name: String, from folder: URL, into target: inout UserState) -> Data? {
        guard Self.isStateFile(name), let data = SharedFolder.read(folder.appendingPathComponent(name)) else { return nil }
        switch name {
        case Self.likesFile:
            if let likes = try? Self.decoder.decode(LikesState.self, from: data) { target.likes.merge(likes) }
        case Self.ratingsFile:
            if let ratings = try? Self.decoder.decode([String: AlbumRatingChange].self, from: data) { target.mergeRatings(ratings) }
        case Self.playlistsFile:
            if let playlists = try? Self.decoder.decode([String: SharedPlaylist].self, from: data) { target.mergePlaylists(playlists) }
        default:
            let events = data.split(separator: 0x0A).compactMap { try? Self.decoder.decode(PlaybackEvent.self, from: Data($0)) }
            target.appendAll(events)
        }
        return data
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}
