import Foundation

public struct ListeningStats: Sendable {
    public struct Item: Sendable, Identifiable, Hashable {
        public var id: String { key }
        public var key: String
        public var title: String
        public var subtitle: String?
        public var plays: Int
        public var seconds: Double
    }

    public var plays = 0
    public var seconds: Double = 0
    public var tracks = 0
    public var artists = 0
    public var topArtists: [Item] = []
    public var topAlbums: [Item] = []
    public var topTracks: [Item] = []
    /// Listening time per local calendar day, oldest first, gaps filled with zero.
    public var days: [(day: Date, seconds: Double)] = []

    public init() {}
}

/// Plays are recorded once a track counts as listened (the scrobble rule), whether or not any service is connected.
extension LibraryStore {
    func createHistory() throws {
        try db.exec("""
            CREATE TABLE IF NOT EXISTS plays(
                path TEXT NOT NULL, at REAL NOT NULL, artist TEXT, title TEXT, album TEXT, duration REAL
            );
            CREATE INDEX IF NOT EXISTS plays_at ON plays(at);
            CREATE INDEX IF NOT EXISTS plays_path ON plays(path);
            CREATE TABLE IF NOT EXISTS play_events(
                id TEXT PRIMARY KEY, track_id TEXT NOT NULL, started_at REAL NOT NULL,
                listened_duration REAL NOT NULL, device_id TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS play_events_started_at ON play_events(started_at);
            """)
    }

    public func recordPlay(_ m: TrackMetadata, at date: Date) {
        locked {
            try? db.prepare("INSERT INTO plays(path, at, artist, title, album, duration) VALUES(?, ?, ?, ?, ?, ?)")
                .bind([m.path.pathKey, date.timeIntervalSince1970, m.artist, m.displayTitle, m.album, m.duration]).run()
        }
    }

    /// A local play: the event (shared with other devices) and a history row with the track's own duration.
    @discardableResult
    public func recordPlay(_ metadata: TrackMetadata, event: PlaybackEvent) -> Bool {
        guard event.isValid else { return false }
        return locked {
            var inserted = false
            try? db.transaction {
                let exists = try db.prepare("SELECT 1 FROM play_events WHERE id = ?")
                guard !exists.bind([event.id.uuidString]).step() else { return }
                try db.prepare("INSERT INTO play_events(id, track_id, started_at, listened_duration, device_id) VALUES(?, ?, ?, ?, ?)")
                    .bind([event.id.uuidString, event.trackID, event.startedAt.timeIntervalSince1970,
                           event.listenedDuration, event.deviceID]).run()
                try db.prepare("INSERT INTO plays(path, at, artist, title, album, duration) VALUES(?, ?, ?, ?, ?, ?)")
                    .bind([metadata.path.pathKey, event.startedAt.timeIntervalSince1970, metadata.artist,
                           metadata.displayTitle, metadata.album, metadata.duration]).run()
                inserted = true
            }
            return inserted
        }
    }

    /// Imports other devices' plays. Events already stored cost one primary-key lookup each; the library is
    /// only read when something is new. A play Last.fm already brought in (same title within 90 s) is not
    /// counted twice.
    @discardableResult
    public func importPlaybackEvents(_ events: [PlaybackEvent], excludingDevice device: String? = nil) -> Int {
        locked {
            guard let exists = try? db.prepare("SELECT 1 FROM play_events WHERE id = ?") else { return 0 }
            let fresh = events.filter { $0.isValid && $0.deviceID != device && !exists.bind([$0.id.uuidString]).step() }
            guard !fresh.isEmpty,
                  let insertEvent = try? db.prepare("INSERT OR IGNORE INTO play_events(id, track_id, started_at, listened_duration, device_id) VALUES(?, ?, ?, ?, ?)"),
                  let counted = try? db.prepare("SELECT 1 FROM plays WHERE at BETWEEN ? AND ? AND lower(title) = lower(?) LIMIT 1"),
                  let insertPlay = try? db.prepare("INSERT INTO plays(path, at, artist, title, album, duration) VALUES(?, ?, ?, ?, ?, ?)")
            else { return 0 }
            let index = trackIndex()
            var imported = 0
            try? db.transaction {
                for event in fresh {
                    insertEvent.bind([event.id.uuidString, event.trackID, event.startedAt.timeIntervalSince1970,
                                      event.listenedDuration, event.deviceID]).run()
                    let at = event.startedAt.timeIntervalSince1970
                    let m = index.metadata(for: event.trackID)
                    let title = m?.displayTitle ?? String(event.trackID.split(separator: "|", omittingEmptySubsequences: false).last ?? "")
                    if counted.bind([at - 90, at + 90, title]).step() { continue }
                    insertPlay.bind([m?.path.pathKey ?? "shared:\(event.trackID)", at, m?.artist ?? m?.albumArtist,
                                     title, m?.album, m?.duration ?? event.listenedDuration]).run()
                    imported += 1
                }
            }
            return imported
        }
    }

    /// Track ID to indexed track, built in one pass; the album-less fallback finds tracks filed under another album.
    public func trackIndex() -> TrackIndex {
        locked {
            var index = TrackIndex()
            guard let q = try? db.prepare("SELECT path, artist, album, album_artist, title, duration FROM tracks WHERE title IS NOT NULL ORDER BY path") else { return index }
            while q.step() {
                var m = TrackMetadata(path: q.string(0) ?? "", mtime: 0, size: 0)
                m.artist = q.string(1)
                m.album = q.string(2)
                m.albumArtist = q.string(3)
                m.title = q.string(4)
                m.duration = q.double(5)
                index.add(m)
            }
            return index
        }
    }

    public func stats(since: Date?, limit: Int = 25) -> ListeningStats {
        let from = since?.timeIntervalSince1970 ?? 0
        return locked {
            var s = ListeningStats()
            if let q = try? db.prepare("SELECT COUNT(*), TOTAL(duration), COUNT(DISTINCT path), COUNT(DISTINCT lower(artist)) FROM plays WHERE at >= ?"),
               q.bind([from]).step() {
                s.plays = q.int(0) ?? 0
                s.seconds = q.double(1)
                s.tracks = q.int(2) ?? 0
                s.artists = q.int(3) ?? 0
            }
            s.topArtists = items("""
                SELECT lower(artist), MAX(artist), NULL, COUNT(*), TOTAL(duration) FROM plays
                WHERE at >= ? AND artist IS NOT NULL GROUP BY lower(artist) ORDER BY 4 DESC, 5 DESC LIMIT ?
                """, from, limit)
            s.topAlbums = items("""
                SELECT lower(album) || '|' || lower(IFNULL(artist, '')), MAX(album), MAX(artist), COUNT(*), TOTAL(duration) FROM plays
                WHERE at >= ? AND album IS NOT NULL GROUP BY 1 ORDER BY 4 DESC, 5 DESC LIMIT ?
                """, from, limit)
            s.topTracks = items("""
                SELECT MAX(path), MAX(title), MAX(artist), COUNT(*), TOTAL(duration) FROM plays
                WHERE at >= ? GROUP BY lower(IFNULL(artist, '')) || '|' || lower(IFNULL(title, path))
                ORDER BY 4 DESC, MAX(at) DESC LIMIT ?
                """, from, limit)
            s.days = days(since: since)
            return s
        }
    }

    private func items(_ sql: String, _ from: Double, _ limit: Int) -> [ListeningStats.Item] {
        guard let q = try? db.prepare(sql) else { return [] }
        q.bind([from, limit])
        var out: [ListeningStats.Item] = []
        while q.step() {
            out.append(.init(key: q.string(0) ?? "", title: q.string(1) ?? "", subtitle: q.string(2), plays: q.int(3) ?? 0, seconds: q.double(4)))
        }
        return out
    }

    private func days(since: Date?) -> [(day: Date, seconds: Double)] {
        guard let q = try? db.prepare("SELECT at, duration FROM plays WHERE at >= ? ORDER BY at") else { return [] }
        q.bind([since?.timeIntervalSince1970 ?? 0])
        let cal = Calendar.current
        var byDay: [Date: Double] = [:]
        var first: Date?
        while q.step() {
            let d = cal.startOfDay(for: Date(timeIntervalSince1970: q.double(0)))
            first = first ?? d
            byDay[d, default: 0] += q.double(1)
        }
        guard var day = since.map(cal.startOfDay) ?? first else { return [] }
        let today = cal.startOfDay(for: Date())
        var out: [(Date, Double)] = []
        while day <= today {
            out.append((day, byDay[day] ?? 0))
            day = cal.date(byAdding: .day, value: 1, to: day)!
        }
        return out
    }

    // MARK: Smart playlists

    public enum SmartList: String, CaseIterable, Sendable {
        case mostPlayed, recentlyPlayed, recentlyAdded, neverPlayed, liked, highlyRated, unrated

        public var title: String {
            switch self {
            case .mostPlayed: return "Most Played"
            case .recentlyPlayed: return "Recently Played"
            case .recentlyAdded: return "Recently Added"
            case .neverPlayed: return "Never Played"
            case .liked: return "Liked"
            case .highlyRated: return "Highly Rated"
            case .unrated: return "Unrated Albums"
            }
        }
    }

    public func smartList(_ kind: SmartList, userState: UserState? = nil, limit: Int = 200) -> [String] {
        if kind == .liked || kind == .highlyRated || kind == .unrated {
            guard let userState else { return [] }
            let liked = kind == .liked ? userState.likes.likedIDs : []
            guard kind != .liked || !liked.isEmpty else { return [] }
            // Every like is listed; rating lists keep the limit, newest albums first.
            let order = kind == .liked ? "path" : "mtime DESC, path"
            return locked {
                guard let q = try? db.prepare("SELECT path, artist, album, album_artist, title FROM tracks ORDER BY \(order)") else { return [] }
                var paths: [String] = []
                var ratings: [String: Int?] = [:]
                while q.step(), kind == .liked || paths.count < limit {
                    guard let path = q.string(0), let artist = q.string(1) ?? q.string(3) else { continue }
                    let album = q.string(2)
                    let matches: Bool
                    if kind == .liked {
                        matches = q.string(4).map { liked.contains(TrackIdentity.trackID(artist: artist, album: album, title: $0)) } ?? false
                    } else if let album {
                        let id = TrackIdentity.albumID(artist: artist, album: album)
                        let rating = ratings[id] ?? userState.albumRating(for: id)
                        ratings[id] = rating
                        matches = kind == .highlyRated ? (rating ?? 0) >= 8 : rating == nil
                    } else {
                        matches = false
                    }
                    if matches { paths.append(path) }
                }
                return paths
            }
        }
        let sql: String
        switch kind {
        case .mostPlayed:
            sql = "SELECT path FROM plays WHERE path IN (SELECT path FROM tracks) GROUP BY path ORDER BY COUNT(*) DESC, MAX(at) DESC LIMIT ?"
        case .recentlyPlayed:
            sql = "SELECT path FROM plays WHERE path IN (SELECT path FROM tracks) GROUP BY path ORDER BY MAX(at) DESC LIMIT ?"
        case .recentlyAdded:
            sql = "SELECT path FROM tracks ORDER BY mtime DESC, path LIMIT ?"
        case .neverPlayed:
            sql = "SELECT path FROM tracks WHERE path NOT IN (SELECT path FROM plays) ORDER BY mtime DESC, path LIMIT ?"
        case .liked, .highlyRated, .unrated:
            return []
        }
        return locked {
            guard let q = try? db.prepare(sql) else { return [] }
            q.bind([limit])
            var out: [String] = []
            while q.step() { if let p = q.string(0) { out.append(p) } }
            return out
        }
    }

    public func playCount(_ path: String) -> (plays: Int, last: Date?) {
        locked {
            guard let q = try? db.prepare("SELECT COUNT(*), MAX(at) FROM plays WHERE path = ?"), q.bind([path.pathKey]).step() else { return (0, nil) }
            let n = q.int(0) ?? 0
            return (n, n > 0 ? Date(timeIntervalSince1970: q.double(1)) : nil)
        }
    }
}

/// A play from another device or app, as reported by Last.fm.
public struct ImportedPlay: Sendable, Equatable {
    public var artist: String
    public var title: String
    public var album: String?
    public var at: Date

    public init(artist: String, title: String, album: String?, at: Date) {
        self.artist = artist
        self.title = title
        self.album = album
        self.at = at
    }
}

extension LibraryStore {
    /// Adds plays not already recorded (same title within 90 s), matched to library files by artist and title
    /// so they count for smart playlists and listening time. Returns how many were added.
    @discardableResult
    public func importPlays(_ plays: [ImportedPlay]) -> Int {
        guard !plays.isEmpty else { return 0 }
        func key(_ a: String?, _ t: String?) -> String {
            (a ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) + "|"
                + (t ?? "").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        return locked {
            var library: [String: (String, Double)] = [:]
            if let q = try? db.prepare("SELECT path, artist, title, duration FROM tracks WHERE title IS NOT NULL") {
                while q.step() {
                    if let p = q.string(0) { library[key(q.string(1), q.string(2))] = library[key(q.string(1), q.string(2))] ?? (p, q.double(3)) }
                }
            }
            guard let exists = try? db.prepare("SELECT 1 FROM plays WHERE at BETWEEN ? AND ? AND lower(title) = lower(?) LIMIT 1"),
                  let insert = try? db.prepare("INSERT INTO plays(path, at, artist, title, album, duration) VALUES(?, ?, ?, ?, ?, ?)")
            else { return 0 }
            var added = 0
            try? db.transaction {
                for p in plays {
                    let t = p.at.timeIntervalSince1970
                    if exists.bind([t - 90, t + 90, p.title]).step() { continue }
                    let match = library[key(p.artist, p.title)]
                    insert.bind([match?.0 ?? "lastfm:\(p.artist) — \(p.title)", t, p.artist, p.title, p.album, match?.1 ?? 0]).run()
                    added += 1
                }
            }
            return added
        }
    }
}

public struct TrackIndex: Sendable {
    private var full: [String: TrackMetadata] = [:]
    private var loose: [String: TrackMetadata] = [:]

    public init() {}

    mutating func add(_ m: TrackMetadata) {
        guard let id = TrackIdentity.trackID(m) else { return }
        if full[id] == nil { full[id] = m }
        let l = TrackIdentity.looseID(id)
        if loose[l] == nil { loose[l] = m }
    }

    public func metadata(for trackID: String) -> TrackMetadata? {
        full[trackID] ?? loose[TrackIdentity.looseID(trackID)]
    }

    public func url(for trackID: String) -> URL? {
        metadata(for: trackID).map { URL(fileURLWithPath: $0.path) }
    }
}
