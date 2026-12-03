import Foundation
import KveikurCore

public struct ExportResult {
    public var folder: URL
    public var likes = 0, ratings = 0, playlists = 0
    public var stateEvents = 0, plays = 0, playEvents = 0
    public var playlistFiles = 0
    public var listenBrainzListens = 0, listenBrainzSkipped = 0
    public var warnings: [String] = []
}

/// Writes `<parent>/kveikur-backup-YYYY-MM-DD/` (a numeric suffix if it exists; nothing is overwritten):
///
///     backup.json        native bundle, read back by `import`
///     plays.csv          every play, one row each
///     listenbrainz.json  listens for ListenBrainz
///     state/             the state files as they are on disk (likes, ratings, playlists, history)
///     playlists/         the .m3u8 files
///
/// The app's files and the database are only read; the database through a read-only connection.
public enum Exporter {
    public static func run(_ from: Locations, to parent: URL, now: Date = Date()) throws -> ExportResult {
        let fm = FileManager.default
        var result = ExportResult(folder: parent)

        let store = UserStateStore(folder: from.stateFolder, deviceID: from.deviceID)
        store.refresh()
        let state = store.snapshot()

        var plays: [PlayRow] = []
        var events: [EventRow] = []
        if let db = try ReadOnlyDB(url: from.database) {
            plays = try db.plays()
            events = try db.playEvents()
            if !db.hasTable("plays") { result.warnings.append("the database has no plays table") }
        } else {
            result.warnings.append("no database at \(from.database.path)")
        }

        let stateNames = ((try? fm.contentsOfDirectory(atPath: from.stateFolder.path)) ?? []).filter(isStateFile).sorted()
        if stateNames.isEmpty { result.warnings.append("no state files in \(from.stateFolder.path)") }
        let playlistURLs = ((try? fm.contentsOfDirectory(at: from.playlistsFolder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .filter(AudioFiles.isPlaylist).sorted { $0.lastPathComponent < $1.lastPathComponent }
        if playlistURLs.isEmpty { result.warnings.append("no playlist files in \(from.playlistsFolder.path)") }

        let iso = ISO8601DateFormatter()
        let bundle = BackupBundle(createdAt: iso.string(from: now), state: StateBundle(state), plays: plays, playEvents: events,
                                  playlistFiles: playlistURLs.map(\.lastPathComponent))

        let folder = try newFolder(in: parent, now: now)
        result.folder = folder
        try JSONFiles.encoder().encode(bundle).write(to: folder.appendingPathComponent("backup.json"), options: .atomic)
        try Data(Formats.csv(plays).utf8).write(to: folder.appendingPathComponent("plays.csv"), options: .atomic)
        let lb = try Formats.listenBrainz(plays)
        try lb.data.write(to: folder.appendingPathComponent("listenbrainz.json"), options: .atomic)

        try copy(stateNames.map { from.stateFolder.appendingPathComponent($0) }, into: folder.appendingPathComponent("state", isDirectory: true))
        try copy(playlistURLs, into: folder.appendingPathComponent("playlists", isDirectory: true))

        result.likes = state.likes.likedIDs.count
        result.ratings = state.ratings.count
        result.playlists = state.playlists.count
        result.stateEvents = state.history.count
        result.plays = plays.count
        result.playEvents = events.count
        result.playlistFiles = playlistURLs.count
        result.listenBrainzListens = lb.listens
        result.listenBrainzSkipped = lb.skipped
        return result
    }

    static func isStateFile(_ name: String) -> Bool {
        ["likes.json", "ratings.json", "playlists.json"].contains(name) || (name.hasPrefix("history-") && name.hasSuffix(".jsonl"))
    }

    private static func newFolder(in parent: URL, now: Date) throws -> URL {
        let fm = FileManager.default
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        let base = "kveikur-backup-" + f.string(from: now)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        var n = 1
        while true {
            let url = parent.appendingPathComponent(n == 1 ? base : "\(base)-\(n)", isDirectory: true)
            if !fm.fileExists(atPath: url.path) {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
                return url
            }
            n += 1
        }
    }

    private static func copy(_ files: [URL], into folder: URL) throws {
        guard !files.isEmpty else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for url in files { try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent)) }
    }
}
