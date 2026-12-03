import Foundation

/// The tool's own results and resume state: `~/Library/Application Support/Kveikur/kveikur-loudness/results.json`.
public struct ResultsFile: Codable {
    public struct Track: Codable {
        public var mtime: Double
        public var size: Int64
        public var lufs: Double?
        public var samplePeak: Float
        public var truePeak: Float
        public var seconds: Double
        public var replayGainDB: Double?

        public init(mtime: Double, size: Int64, lufs: Double?, samplePeak: Float, truePeak: Float, seconds: Double, replayGainDB: Double?) {
            self.mtime = mtime; self.size = size; self.lufs = lufs; self.samplePeak = samplePeak
            self.truePeak = truePeak; self.seconds = seconds; self.replayGainDB = replayGainDB
        }
    }

    public struct Album: Codable {
        /// "path|mtime|size" of every member when the album was measured; a change invalidates the album.
        public var signature: [String]
        public var lufs: Double?
        public var samplePeak: Float
        public var truePeak: Float
        public var replayGainDB: Double?

        public init(signature: [String], lufs: Double?, samplePeak: Float, truePeak: Float, replayGainDB: Double?) {
            self.signature = signature; self.lufs = lufs; self.samplePeak = samplePeak
            self.truePeak = truePeak; self.replayGainDB = replayGainDB
        }
    }

    public var version = 1
    public var tracks: [String: Track] = [:]
    public var albums: [String: Album] = [:]

    public init() {}

    public static func url(directory: URL = LibraryIndex.toolDirectory("kveikur-loudness")) -> URL {
        directory.appendingPathComponent("results.json")
    }

    public static func load(directory: URL = LibraryIndex.toolDirectory("kveikur-loudness")) -> ResultsFile {
        (try? Data(contentsOf: url(directory: directory))).flatMap { try? JSONDecoder().decode(ResultsFile.self, from: $0) } ?? ResultsFile()
    }

    public func save(directory: URL = LibraryIndex.toolDirectory("kveikur-loudness")) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(self).write(to: Self.url(directory: directory), options: .atomic)
    }

    public static func signature(_ members: [(path: String, mtime: Double, size: Int64)]) -> [String] {
        members.map { "\($0.path)|\($0.mtime)|\($0.size)" }
    }

    /// True when `track` was measured for the file as it is now.
    public func isCurrent(_ path: String, mtime: Double, size: Int64) -> Bool {
        guard let t = tracks[path] else { return false }
        return t.mtime == mtime && t.size == size
    }
}

/// Measured gain and peak in the app's own cache, `~/Library/Application Support/Kveikur/replaygain.json`.
/// The format is `ReplayGainStore`'s: `{ path: { mtime, gain, peak } }` with the audio file's modification date as
/// seconds since 1970, gain in dB relative to -18 LUFS and a linear peak. The app reads it at launch and uses it
/// for files without ReplayGain tags.
public enum AppReplayGainCache {
    public struct Entry: Codable, Equatable {
        public var mtime: Double
        public var gain: Float
        public var peak: Float

        public init(mtime: Double, gain: Float, peak: Float) { self.mtime = mtime; self.gain = gain; self.peak = peak }
    }

    public static func url(directory: URL = LibraryIndex.supportDirectory) -> URL {
        directory.appendingPathComponent("replaygain.json")
    }

    /// Adds or replaces `entries` and keeps every other entry as it was. An existing file that can't be
    /// decoded is left alone (throws) rather than overwritten.
    public static func merge(_ entries: [String: Entry], directory: URL = LibraryIndex.supportDirectory) throws {
        let file = url(directory: directory)
        var all: [String: Entry] = [:]
        if FileManager.default.fileExists(atPath: file.path) {
            all = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: file))
        }
        for (k, v) in entries { all[k] = v }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(all).write(to: file, options: .atomic)
    }
}
