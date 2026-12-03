import Foundation
import SQLite3

/// A read-only connection to `library.sqlite`: nothing is created, no pragma or table is touched.
final class ReadOnlyDB {
    private var handle: OpaquePointer?

    /// Nil when the file does not exist.
    init?(url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close_v2(handle)
            throw BackupError.database("\(url.path): \(message)")
        }
    }

    deinit { sqlite3_close_v2(handle) }

    func hasTable(_ name: String) -> Bool {
        var found = false
        _ = try? rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '\(name)'") { _ in found = true }
        return found
    }

    func rows(_ sql: String, _ body: (Row) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw BackupError.database(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(stmt) }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: body(Row(stmt: stmt))
            case SQLITE_DONE: return
            default: throw BackupError.database(String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    struct Row {
        let stmt: OpaquePointer

        func string(_ i: Int32) -> String? {
            sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }

        func double(_ i: Int32) -> Double? {
            sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i)
        }
    }

    func plays() throws -> [PlayRow] {
        guard hasTable("plays") else { return [] }
        var out: [PlayRow] = []
        try rows("SELECT path, at, artist, title, album, duration FROM plays ORDER BY at, rowid") { r in
            out.append(PlayRow(path: r.string(0) ?? "", at: r.double(1) ?? 0, artist: r.string(2), title: r.string(3),
                               album: r.string(4), duration: r.double(5)))
        }
        return out
    }

    func playEvents() throws -> [EventRow] {
        guard hasTable("play_events") else { return [] }
        var out: [EventRow] = []
        try rows("SELECT id, track_id, started_at, listened_duration, device_id FROM play_events ORDER BY started_at, id") { r in
            out.append(EventRow(id: r.string(0) ?? "", trackID: r.string(1) ?? "", startedAt: r.double(2) ?? 0,
                                listenedDuration: r.double(3) ?? 0, deviceID: r.string(4) ?? ""))
        }
        return out
    }
}
