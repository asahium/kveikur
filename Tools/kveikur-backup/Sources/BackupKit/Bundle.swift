import Foundation
import KveikurCore

/// The native bundle (`backup.json`). Dates are Unix seconds, so the file reads the same everywhere.
public struct BackupBundle: Codable, Equatable {
    public static let format = "kveikur-backup"
    public static let version = 1

    public var format = BackupBundle.format
    public var version = BackupBundle.version
    public var createdAt: String
    public var state: StateBundle
    /// The `plays` table: every counted play, including tracks without tags.
    public var plays: [PlayRow]
    /// The `play_events` table.
    public var playEvents: [EventRow]
    /// File names under `playlists/` next to `backup.json`.
    public var playlistFiles: [String]

    public init(createdAt: String, state: StateBundle, plays: [PlayRow], playEvents: [EventRow], playlistFiles: [String]) {
        self.createdAt = createdAt
        self.state = state
        self.plays = plays
        self.playEvents = playEvents
        self.playlistFiles = playlistFiles
    }
}

public struct PlayRow: Codable, Equatable {
    public var path: String
    public var at: Double
    public var artist: String?
    public var title: String?
    public var album: String?
    public var duration: Double?

    public init(path: String, at: Double, artist: String? = nil, title: String? = nil, album: String? = nil, duration: Double? = nil) {
        self.path = path
        self.at = at
        self.artist = artist
        self.title = title
        self.album = album
        self.duration = duration
    }
}

public struct EventRow: Codable, Equatable {
    public var id: String
    public var trackID: String
    public var startedAt: Double
    public var listenedDuration: Double
    public var deviceID: String

    public init(id: String, trackID: String, startedAt: Double, listenedDuration: Double, deviceID: String) {
        self.id = id
        self.trackID = trackID
        self.startedAt = startedAt
        self.listenedDuration = listenedDuration
        self.deviceID = deviceID
    }

    init(_ e: PlaybackEvent) {
        self.init(id: e.id.uuidString, trackID: e.trackID, startedAt: e.startedAt.timeIntervalSince1970,
                  listenedDuration: e.listenedDuration, deviceID: e.deviceID)
    }

    var event: PlaybackEvent? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        let e = PlaybackEvent(id: uuid, trackID: trackID, startedAt: Date(timeIntervalSince1970: startedAt),
                              listenedDuration: listenedDuration, deviceID: deviceID)
        return e.isValid ? e : nil
    }
}

public struct StateBundle: Codable, Equatable {
    public struct Rating: Codable, Equatable {
        public var rating: Int?
        public var updatedAt: Double
    }

    public struct Playlist: Codable, Equatable {
        public var id: String
        public var name: String
        public var trackIDs: [String]
        public var updatedAt: Double
    }

    public var likesAdded: [String: Double]
    public var likesRemoved: [String: Double]
    public var ratings: [String: Rating]
    public var playlists: [String: Playlist]
    public var history: [EventRow]

    init(_ s: UserState) {
        func unix(_ d: [String: Date]) -> [String: Double] { d.mapValues(\.timeIntervalSince1970) }
        likesAdded = unix(s.likes.added)
        likesRemoved = unix(s.likes.removed)
        ratings = s.ratings.mapValues { Rating(rating: $0.rating, updatedAt: $0.updatedAt.timeIntervalSince1970) }
        playlists = s.playlists.mapValues {
            Playlist(id: $0.id, name: $0.name, trackIDs: $0.trackIDs, updatedAt: $0.updatedAt.timeIntervalSince1970)
        }
        history = s.history.map(EventRow.init)
    }

    var userState: UserState {
        var s = UserState()
        func dates(_ d: [String: Double]) -> [String: Date] { d.mapValues { Date(timeIntervalSince1970: $0) } }
        s.likes.added = dates(likesAdded)
        s.likes.removed = dates(likesRemoved)
        s.ratings = ratings.mapValues { AlbumRatingChange(rating: $0.rating, updatedAt: Date(timeIntervalSince1970: $0.updatedAt)) }
        s.playlists = playlists.mapValues {
            SharedPlaylist(id: $0.id, name: $0.name, trackIDs: $0.trackIDs, updatedAt: Date(timeIntervalSince1970: $0.updatedAt))
        }
        s.appendAll(history.compactMap(\.event))
        return s
    }
}

public enum BackupError: Error, CustomStringConvertible {
    case kveikurRunning
    case notABundle(String)
    case unsupportedVersion(Int)
    case database(String)

    public var description: String {
        switch self {
        case .kveikurRunning: return "Kveikur is running; quit it before importing (or use --dry-run)"
        case .notABundle(let why): return "not a Kveikur backup: \(why)"
        case .unsupportedVersion(let v): return "backup format version \(v) is not supported (this tool reads version \(BackupBundle.version))"
        case .database(let why): return "database: \(why)"
        }
    }
}

enum JSONFiles {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }
}
