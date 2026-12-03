import Foundation
import IOKit.ps
import KveikurCore
import SQLite3

/// A row of Kveikur's `tracks` table, read without touching the app's index.
public struct IndexedTrack: Sendable {
    public var path: String
    public var folder: String
    public var sampleRate: Double
    public var bitDepth: Int
    public var channels: Int
    public var duration: Double
    public var codec: String
    public var lossless: Bool

    public init(path: String, folder: String, sampleRate: Double = 0, bitDepth: Int = 0, channels: Int = 0,
                duration: Double = 0, codec: String = "", lossless: Bool = false) {
        self.path = path
        self.folder = folder
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.duration = duration
        self.codec = codec
        self.lossless = lossless
    }
}

public enum LibraryIndex {
    public static var supportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kveikur", isDirectory: true)
    }

    public static var defaultIndexURL: URL { supportDirectory.appendingPathComponent("library.sqlite") }

    /// Opens the index read-only (the app may be writing it: WAL) and returns every track.
    public static func readTracks(at url: URL = defaultIndexURL) throws -> [IndexedTrack] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw NSError(domain: "Kveikur", code: 10, userInfo: [NSLocalizedDescriptionKey: "can't open \(url.path) read-only"])
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 5000)
        var stmt: OpaquePointer?
        let sql = "SELECT path, folder, sample_rate, bit_depth, channels, duration, codec, lossless FROM tracks"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "Kveikur", code: 11, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        var out: [IndexedTrack] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(IndexedTrack(path: text(0), folder: text(1), sampleRate: sqlite3_column_double(stmt, 2),
                                    bitDepth: Int(sqlite3_column_int(stmt, 3)), channels: Int(sqlite3_column_int(stmt, 4)),
                                    duration: sqlite3_column_double(stmt, 5), codec: text(6), lossless: sqlite3_column_int(stmt, 7) != 0))
        }
        return out
    }

    /// `libraryRoots` from the app's defaults (read only).
    public static func roots() -> [String] {
        UserDefaults(suiteName: "dev.kveikur.player")?.stringArray(forKey: "libraryRoots") ?? []
    }

    /// Tracks under `limits` (folders or files); with none, tracks under the library roots.
    public static func select(_ tracks: [IndexedTrack], roots: [String], limits: [String]) -> [IndexedTrack] {
        let scope = limits.isEmpty ? roots : limits
        func inside(_ path: String, _ base: String) -> Bool {
            path == base || path.hasPrefix(base.hasSuffix("/") ? base : base + "/")
        }
        return tracks.filter { t in scope.contains { inside(t.path, $0) } }.sorted { $0.path < $1.path }
    }

    /// An album is the tracks of one folder, or of one CUE sheet.
    public static func albumKey(_ t: IndexedTrack) -> String {
        let url = URL(fileURLWithPath: t.path)
        return CueTrackRef.isCue(url) ? url.deletingLastPathComponent().path : t.folder
    }

    public static func group(_ tracks: [IndexedTrack]) -> [(key: String, tracks: [IndexedTrack])] {
        Dictionary(grouping: tracks, by: albumKey).map { (key: $0.key, tracks: $0.value.sorted { $0.path < $1.path }) }
            .sorted { $0.key < $1.key }
    }

    /// The file on disk behind a track (the image for CUE tracks).
    public static func audioFile(_ path: String) -> URL { CueTrackRef.audioFile(URL(fileURLWithPath: path)) }

    /// Identity of a finished item: mtime and size of the audio file.
    public static func fileStamp(_ path: String) -> (mtime: Double, size: Int64)? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: audioFile(path).path),
              let d = a[.modificationDate] as? Date, let s = a[.size] as? NSNumber else { return nil }
        return (d.timeIntervalSince1970, s.int64Value)
    }

    /// The tool's own folder, `~/Library/Application Support/Kveikur/<tool>/`.
    public static func toolDirectory(_ tool: String) -> URL {
        supportDirectory.appendingPathComponent(tool, isDirectory: true)
    }
}

public enum Power {
    public static func onBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }
}
