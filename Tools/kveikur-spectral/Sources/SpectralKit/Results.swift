import Foundation

/// Results and resume state: `~/Library/Application Support/Kveikur/kveikur-spectral/results.json`.
public struct ResultsFile: Codable {
    public struct Entry: Codable {
        public var mtime: Double
        public var size: Int64
        public var report: TrackReport

        public init(mtime: Double, size: Int64, report: TrackReport) {
            self.mtime = mtime
            self.size = size
            self.report = report
        }
    }

    /// Bumped when the method changes, so old verdicts are measured again.
    public static let method = 2

    public var version = ResultsFile.method
    public var tracks: [String: Entry] = [:]

    public init() {}

    public static func url(directory: URL = LibraryIndex.toolDirectory("kveikur-spectral")) -> URL {
        directory.appendingPathComponent("results.json")
    }

    public static func load(directory: URL = LibraryIndex.toolDirectory("kveikur-spectral")) -> ResultsFile {
        guard let data = try? Data(contentsOf: url(directory: directory)),
              let r = try? JSONDecoder().decode(ResultsFile.self, from: data), r.version == method else { return ResultsFile() }
        return r
    }

    public func save(directory: URL = LibraryIndex.toolDirectory("kveikur-spectral")) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(self).write(to: Self.url(directory: directory), options: .atomic)
    }

    /// The stored report when the file is unchanged (same mtime and size) since it was measured.
    public func current(_ path: String, mtime: Double, size: Int64) -> TrackReport? {
        guard let e = tracks[path], e.mtime == mtime, e.size == size else { return nil }
        return e.report
    }
}

public struct AlbumSummary: Codable {
    public var folder: String
    public var tracks: Int
    public var flaggedTracks: Int
    /// Number of tracks per flag kind.
    public var flagCounts: [String: Int]
    public var medianCutoffHz: Double?

    public init(folder: String, reports: [TrackReport]) {
        self.folder = folder
        tracks = reports.count
        flaggedTracks = reports.filter { !$0.flags.isEmpty }.count
        flagCounts = Dictionary(reports.flatMap(\.flags).map { ($0.kind.rawValue, 1) }, uniquingKeysWith: +)
        let cuts = reports.compactMap(\.cutoffHz).sorted()
        medianCutoffHz = cuts.isEmpty ? nil : cuts[cuts.count / 2]
    }
}
