import Foundation
import KveikurCore

public struct ImportPlan: Equatable {
    /// Tracks whose like or unlike entry is new or newer than the local one.
    public var likes = 0
    public var ratings = 0
    public var playlists = 0
    /// Events added to the shared-state history files.
    public var stateEvents = 0
    /// Rows added to `plays`.
    public var plays = 0
    /// Rows added to `play_events`.
    public var playEvents = 0
    /// Playlist files copied because no file of that name exists yet.
    public var playlistFiles = 0
    /// Playlist files left alone because a file of that name exists.
    public var playlistFilesKept = 0
    /// Events in the bundle that are not valid and are ignored, as the app ignores them.
    public var invalidEvents = 0

    public var isEmpty: Bool {
        likes + ratings + playlists + stateEvents + plays + playEvents + playlistFiles == 0
    }
}

/// Merges a native bundle into the app's local state. Nothing is deleted or overwritten: state merges by the
/// same rules the app uses between devices (newest like, rating and playlist revision wins, events by ID), plays
/// already in the database are skipped, and playlist files are only copied when the name is free.
public enum Importer {
    public static func read(_ folder: URL) throws -> BackupBundle {
        let file = folder.appendingPathComponent("backup.json")
        guard let data = try? Data(contentsOf: file) else { throw BackupError.notABundle("no backup.json in \(folder.path)") }
        guard let bundle = try? JSONDecoder().decode(BackupBundle.self, from: data) else {
            throw BackupError.notABundle("backup.json does not decode")
        }
        guard bundle.format == BackupBundle.format else { throw BackupError.notABundle("format is \"\(bundle.format)\"") }
        guard bundle.version == BackupBundle.version else { throw BackupError.unsupportedVersion(bundle.version) }
        return bundle
    }

    /// What `apply` would add right now. Reads only.
    public static func plan(_ bundle: BackupBundle, bundleFolder: URL, into target: Locations) throws -> ImportPlan {
        var plan = ImportPlan()

        let store = UserStateStore(folder: target.stateFolder, deviceID: target.deviceID)
        store.refresh()
        let before = store.snapshot()
        let incoming = bundle.state.userState
        var after = before
        after.merge(incoming)
        let b = before.likes, a = after.likes
        plan.likes = Set(a.added.keys).union(a.removed.keys).filter { b.added[$0] != a.added[$0] || b.removed[$0] != a.removed[$0] }.count
        plan.ratings = after.ratings.filter { before.ratings[$0.key] != $0.value }.count
        plan.playlists = after.playlists.filter { before.playlists[$0.key] != $0.value }.count
        plan.stateEvents = after.history.count - before.history.count
        plan.invalidEvents = bundle.state.history.count + bundle.playEvents.count
            - bundle.state.history.compactMap(\.event).count - bundle.playEvents.compactMap(\.event).count

        let db = try ReadOnlyDB(url: target.database)
        plan.plays = try newPlays(bundle.plays, existing: db?.plays() ?? []).count
        let known = Set(try (db?.playEvents() ?? []).map { $0.id.lowercased() })
        plan.playEvents = newEvents(bundle.playEvents, known: known).count

        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: target.playlistsFolder.path)) ?? [])
        for name in playlistNames(bundle, in: bundleFolder) {
            if existing.contains(name) { plan.playlistFilesKept += 1 } else { plan.playlistFiles += 1 }
        }
        return plan
    }

    /// Refuses while Kveikur runs. Returns what was added.
    @discardableResult
    public static func apply(_ bundle: BackupBundle, bundleFolder: URL, into target: Locations,
                             isRunning: () -> Bool = Locations.kveikurIsRunning) throws -> ImportPlan {
        guard !isRunning() else { throw BackupError.kveikurRunning }
        let plan = try plan(bundle, bundleFolder: bundleFolder, into: target)
        let fm = FileManager.default

        try UserStateStore(folder: target.stateFolder, deviceID: target.deviceID).merge(bundle.state.userState)

        if plan.plays > 0 || plan.playEvents > 0 {
            try fm.createDirectory(at: target.database.deletingLastPathComponent(), withIntermediateDirectories: true)
            let existing = try ReadOnlyDB(url: target.database)
            let plays = try newPlays(bundle.plays, existing: existing?.plays() ?? [])
            let known = Set(try (existing?.playEvents() ?? []).map { $0.id.lowercased() })
            let events = newEvents(bundle.playEvents, known: known)
            let library = try LibraryStore(url: target.database)
            // Plays first: the core adds a play row for an event unless one with the same title is within 90 s,
            // so the original rows (with their real paths) must already be there.
            for p in plays {
                var m = TrackMetadata(path: p.path, mtime: 0, size: 0)
                m.title = p.title
                m.artist = p.artist
                m.album = p.album
                m.duration = p.duration ?? 0
                library.recordPlay(m, at: Date(timeIntervalSince1970: p.at))
            }
            library.importPlaybackEvents(events.compactMap(\.event))
        }

        let names = playlistNames(bundle, in: bundleFolder)
        let free = names.filter { !fm.fileExists(atPath: target.playlistsFolder.appendingPathComponent($0).path) }
        if !free.isEmpty { try fm.createDirectory(at: target.playlistsFolder, withIntermediateDirectories: true) }
        for name in free {
            try fm.copyItem(at: bundleFolder.appendingPathComponent("playlists").appendingPathComponent(name),
                            to: target.playlistsFolder.appendingPathComponent(name))
        }
        return plan
    }

    // MARK: Pieces

    /// Rows with no play of the same title within 90 s in the database, the rule the core uses for imported
    /// plays; rows without a title match on path and time. Judged against the database as it is before the import,
    /// so repeats inside the bundle all come in, and a second import adds nothing.
    static func newPlays(_ plays: [PlayRow], existing: [PlayRow]) -> [PlayRow] {
        var byTitle: [String: [Double]] = [:]
        var untitled = Set<String>()
        for p in existing {
            if let t = p.title { byTitle[asciiLower(t), default: []].append(p.at) } else { untitled.insert(untitledKey(p)) }
        }
        return plays.filter { p in
            if let t = p.title {
                return !(byTitle[asciiLower(t)] ?? []).contains { abs($0 - p.at) <= 90 }
            }
            return !untitled.contains(untitledKey(p))
        }
    }

    private static func untitledKey(_ p: PlayRow) -> String { "\(p.path.pathKey)|\(Int64((p.at * 1000).rounded()))" }

    /// SQLite's `lower()`, which the core's duplicate check uses, only folds ASCII.
    private static func asciiLower(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { ("A"..."Z").contains($0) ? Unicode.Scalar($0.value + 32)! : $0 }))
    }

    static func newEvents(_ events: [EventRow], known: Set<String>) -> [EventRow] {
        var seen = known
        return events.filter { $0.event != nil && seen.insert($0.id.lowercased()).inserted }
    }

    private static func playlistNames(_ bundle: BackupBundle, in folder: URL) -> [String] {
        bundle.playlistFiles.filter { name in
            name == (name as NSString).lastPathComponent && !name.hasPrefix(".") && AudioFiles.isPlaylist(URL(fileURLWithPath: name))
                && FileManager.default.fileExists(atPath: folder.appendingPathComponent("playlists").appendingPathComponent(name).path)
        }
    }
}
