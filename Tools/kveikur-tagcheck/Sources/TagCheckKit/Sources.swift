import Foundation
import KveikurCore
import SQLite3

/// Reads the app's index without ever writing to it: the connection is read-only, so the tables, WAL settings
/// and the NFC migration that `LibraryStore` applies on open are left alone.
public enum IndexReader {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static let columns = """
        path, mtime, size, title, artist, album, album_artist, track_no, track_total, disc_no, disc_total,
        duration, codec, sample_rate, bit_depth, channels, lossless
        """

    public static func read(_ url: URL = LibraryStore.defaultURL()) throws -> [TrackMetadata] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close_v2(db)
            throw Failure(description: "can't open \(url.path): \(msg)")
        }
        defer { sqlite3_close_v2(db) }
        sqlite3_busy_timeout(db, 5000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT \(columns) FROM tracks", -1, &stmt, nil) == SQLITE_OK else {
            throw Failure(description: "can't read the tracks table: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        func int(_ i: Int32) -> Int? { sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, i)) }
        var out: [TrackMetadata] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var t = TrackMetadata(path: text(0) ?? "", mtime: sqlite3_column_double(stmt, 1), size: sqlite3_column_int64(stmt, 2))
            t.title = text(3)
            t.artist = text(4)
            t.album = text(5)
            t.albumArtist = text(6)
            t.trackNumber = int(7)
            t.trackTotal = int(8)
            t.discNumber = int(9)
            t.discTotal = int(10)
            t.duration = sqlite3_column_double(stmt, 11)
            if let codec = text(12) {
                t.format = SourceFormat(codec: codec, sampleRate: sqlite3_column_double(stmt, 13), bitDepth: int(14) ?? 0,
                                        channels: int(15) ?? 0, lossless: (int(16) ?? 0) != 0)
            }
            out.append(t)
        }
        return out
    }

    /// Tracks at or below one of `roots` (a root may also be a single file).
    public static func filter(_ tracks: [TrackMetadata], roots: [String]) -> [TrackMetadata] {
        let keys = roots.map { $0.pathKey }
        return tracks.filter { t in
            keys.contains { t.path == $0 || t.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        }.sorted { $0.path < $1.path }
    }
}

public enum DiskNames {
    /// Names under `folder` (and the folder's own name) as the file system hands them out, that differ from their NFC form.
    /// Files other than audio and cue sheets (lyrics sidecars, covers) are left out unless `allFiles`; folders always count.
    public static func nonNFC(in folder: String, allFiles: Bool = true) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { n in
            guard !n.hasPrefix("."), !n.utf8.elementsEqual(n.pathKey.utf8) else { return false }
            let u = URL(fileURLWithPath: n)
            return allFiles || AudioFiles.isAudio(u) || CueFolders.isSheet(u) || isDirectory(folder + "/" + n)
        }
    }

    /// Per folder: names inside it that are not NFC. Looks at the files of every folder with tracks and at the
    /// folders on the way down from a root (listed under their parent with a trailing "/").
    public static func scan(folders: Set<String>, roots: [String], allFiles: Bool = false) -> [String: [String]] {
        let rootKeys = roots.map { $0.pathKey }
        var dirs = Set<String>()
        for f in folders {
            guard let root = rootKeys.first(where: { f == $0 || f.hasPrefix($0 + "/") }) else { continue }
            var d = f
            while d != root, d.count > root.count, dirs.insert(d).inserted { d = (d as NSString).deletingLastPathComponent }
        }
        var out: [String: [String]] = [:]
        for f in folders {
            let bad = nonNFC(in: f, allFiles: allFiles).filter { !dirs.contains((f + "/" + $0).pathKey) && !isDirectory(f + "/" + $0) }
            if !bad.isEmpty { out[f, default: []] += bad }
        }
        for parent in Set(dirs.map { ($0 as NSString).deletingLastPathComponent }) {
            let bad = nonNFC(in: parent, allFiles: false).filter { dirs.contains((parent + "/" + $0).pathKey) }.map { $0 + "/" }
            if !bad.isEmpty { out[parent, default: []] += bad }
        }
        return out
    }

    static func isDirectory(_ path: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }
}

/// Remembered ReplayGain tag reads, so a rerun only reads new or changed files.
public struct RGCache: Codable {
    public var files: [String: RGFlags] = [:]

    public init() {}

    public static func defaultURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kveikur/kveikur-tagcheck/replaygain.json")
    }

    public static func load(_ url: URL) -> RGCache {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(RGCache.self, from: $0) } ?? RGCache()
    }

    public func save(to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// Entries that are still valid for the indexed stamps.
    public func current(for tracks: [TrackMetadata]) -> [String: RGFlags] {
        var out: [String: RGFlags] = [:]
        for t in tracks { if let f = files[t.path], f.mtime == t.mtime, f.size == t.size { out[t.path] = f } }
        return out
    }
}

public enum ReplayGainScan {
    static func has(_ tags: [String: String], _ key: String) -> Bool {
        tags.contains { $0.key.lowercased() == key && !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    public static func flags(from tags: [String: String], mtime: Double, size: Int64) -> RGFlags {
        RGFlags(mtime: mtime, size: size, track: has(tags, "replaygain_track_gain"), album: has(tags, "replaygain_album_gain"))
    }

    /// Reads the tags of files not in the cache, one at a time. `read` returns the file's tags; `stop` is polled
    /// between files and `wait` blocks while the Mac is on battery. Returns the number of files read.
    @discardableResult
    public static func run(_ tracks: [TrackMetadata], cache: inout RGCache, saveTo url: URL?, saveEvery: Int = 25,
                           read: (TrackMetadata) async -> [String: String], wait: () async -> Void,
                           stop: () -> Bool) async -> Int {
        var done = 0
        for t in tracks {
            if stop() { break }
            if let f = cache.files[t.path], f.mtime == t.mtime, f.size == t.size { continue }
            await wait()
            if stop() { break }
            cache.files[t.path] = flags(from: await read(t), mtime: t.mtime, size: t.size)
            done += 1
            if let url, done % saveEvery == 0 { cache.save(to: url) }
        }
        if let url { cache.save(to: url) }
        return done
    }
}
