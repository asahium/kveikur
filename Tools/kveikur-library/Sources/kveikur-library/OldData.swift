import CryptoKit
import Foundation
import KveikurCore
import SQLite3

struct ToolError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// Reads the app's database through a copy, so the app may run and its file is never migrated or written.
struct DatabaseCopy {
    struct Play { var path: String; var at: Double; var artist: String?; var title: String?; var album: String?; var duration: Double }

    let url: URL

    init(of source: URL, in folder: URL) throws {
        url = folder.appendingPathComponent("library.sqlite")
        try Self.copy(source, to: url)
    }

    static func copy(_ source: URL, to target: URL) throws {
        var from: OpaquePointer?, to: OpaquePointer?
        defer { sqlite3_close_v2(from); sqlite3_close_v2(to) }
        // Not SQLITE_OPEN_READONLY: with the app closed, such a connection can't set up the WAL files and reads nothing.
        guard sqlite3_open_v2(source.path, &from, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_open(target.path, &to) == SQLITE_OK,
              let b = sqlite3_backup_init(to, "main", from, "main") else { throw ToolError("Can't read \(source.path)") }
        sqlite3_busy_timeout(from, 5000)
        let result = sqlite3_backup_step(b, -1)
        sqlite3_backup_finish(b)
        guard result == SQLITE_DONE else { throw ToolError("Can't copy \(source.path)") }
    }

    /// Plays without a shareable event: recorded before events existed, or imported from Last.fm.
    func playsWithoutEvent() -> [Play] {
        var db: OpaquePointer?, q: OpaquePointer?
        defer { sqlite3_finalize(q); sqlite3_close_v2(db) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, """
                SELECT path, at, artist, title, album, duration FROM plays p WHERE path NOT LIKE 'shared:%'
                AND NOT EXISTS (SELECT 1 FROM play_events e WHERE e.started_at BETWEEN p.at - 0.001 AND p.at + 0.001) ORDER BY at
                """, -1, &q, nil) == SQLITE_OK else { return [] }
        func text(_ i: Int32) -> String? { sqlite3_column_text(q, i).map { String(cString: $0) } }
        var out: [Play] = []
        while sqlite3_step(q) == SQLITE_ROW {
            out.append(Play(path: text(0) ?? "", at: sqlite3_column_double(q, 1), artist: text(2), title: text(3), album: text(4),
                            duration: sqlite3_column_double(q, 5)))
        }
        return out
    }
}

extension DatabaseCopy.Play {
    /// The ID depends only on the play, so sharing the history again adds nothing.
    func event(device: String) -> PlaybackEvent? {
        guard let artist, let title, duration > 0 else { return nil }
        let h = Array(SHA256.hash(data: Data("\(at.bitPattern)|\(artist)|\(title)".utf8)))
        let id = UUID(uuid: (h[0], h[1], h[2], h[3], h[4], h[5], h[6] & 0x0F | 0x50, h[7], h[8] & 0x3F | 0x80, h[9], h[10], h[11], h[12], h[13], h[14], h[15]))
        return PlaybackEvent(id: id, trackID: TrackIdentity.trackID(artist: artist, album: album, title: title),
                             startedAt: Date(timeIntervalSince1970: at), listenedDuration: duration, deviceID: device)
    }
}

/// Points the plays in the app's own database at the new folder. Returns how many distinct tracks moved.
func relinkPlays(in database: URL, _ move: (String) -> String?) throws -> Int {
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    var db: OpaquePointer?, q: OpaquePointer?, u: OpaquePointer?
    defer { sqlite3_finalize(q); sqlite3_finalize(u); sqlite3_close_v2(db) }
    guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
          sqlite3_prepare_v2(db, "SELECT DISTINCT path FROM plays", -1, &q, nil) == SQLITE_OK else { throw ToolError("Can't open \(database.path)") }
    var moves: [(String, String)] = []
    while sqlite3_step(q) == SQLITE_ROW {
        if let p = sqlite3_column_text(q, 0).map({ String(cString: $0) }), let new = move(p) { moves.append((p, new)) }
    }
    guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK,
          sqlite3_prepare_v2(db, "UPDATE plays SET path = ? WHERE path = ?", -1, &u, nil) == SQLITE_OK else { throw ToolError("The database is busy") }
    for (old, new) in moves {
        sqlite3_reset(u)
        sqlite3_bind_text(u, 1, new, -1, transient)
        sqlite3_bind_text(u, 2, old, -1, transient)
        guard sqlite3_step(u) == SQLITE_DONE else {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw ToolError("Can't update the history; nothing was changed")
        }
    }
    guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw ToolError("Can't update the history") }
    return moves.count
}
