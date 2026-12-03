import Foundation
import KveikurCore

public struct Issue: Codable, Equatable {
    public var rule: String
    public var message: String
    /// File names (or other values) the message is about.
    public var items: [String]
}

public struct FolderReport: Codable, Equatable {
    public var folder: String
    public var tracks: Int
    public var issues: [Issue]
}

/// Whether a file carries ReplayGain tags; keyed by path + mtime + size in the cache.
public struct RGFlags: Codable, Equatable {
    public var mtime: Double
    public var size: Int64
    public var track: Bool
    public var album: Bool

    public init(mtime: Double, size: Int64, track: Bool, album: Bool) {
        self.mtime = mtime
        self.size = size
        self.track = track
        self.album = album
    }
}

public struct LintResult: Codable {
    public var foldersChecked: Int
    public var tracksChecked: Int
    /// Only folders with at least one issue, sorted by path.
    public var folders: [FolderReport]
    /// Number of folders hit by each rule.
    public var ruleCounts: [String: Int]
}

public enum Rule {
    public static let albumNames = "album-names"
    public static let albumArtists = "album-artists"
    public static let trackNumberMissing = "track-number-missing"
    public static let trackNumberDuplicate = "track-number-duplicate"
    public static let trackNumberGap = "track-number-gap"
    public static let missingArtist = "missing-artist"
    public static let missingTitle = "missing-title"
    public static let sampleRates = "mixed-sample-rates"
    public static let bitDepths = "mixed-bit-depths"
    public static let replayGain = "replaygain-partial"
    public static let nameNotNFC = "name-not-nfc"
}

public enum Lint {
    static func clean(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    static func name(_ t: TrackMetadata) -> String { t.fileName }

    /// "A" (10), "B" (2), most used first.
    static func counted(_ values: [String]) -> String {
        Dictionary(grouping: values, by: { $0 }).sorted { ($0.value.count, $1.key) > ($1.value.count, $0.key) }
            .map { "\"\($0.key)\" (\($0.value.count))" }.joined(separator: ", ")
    }

    static func ranges(_ numbers: [Int]) -> String {
        var out: [String] = []
        var i = 0
        let n = numbers.sorted()
        while i < n.count {
            var j = i
            while j + 1 < n.count, n[j + 1] == n[j] + 1 { j += 1 }
            out.append(j > i + 1 ? "\(n[i])-\(n[j])" : n[i...j].map(String.init).joined(separator: ", "))
            i = j + 1
        }
        return out.joined(separator: ", ")
    }

    /// Tags of one folder. `replayGain` maps path to what the file carries (nil: not read, rule skipped).
    public static func issues(in tracks: [TrackMetadata], replayGain: [String: RGFlags]? = nil) -> [Issue] {
        var out: [Issue] = []

        let albums = tracks.compactMap { clean($0.album) }
        if Set(albums).count > 1 {
            out.append(Issue(rule: Rule.albumNames, message: "\(Set(albums).count) album names: \(counted(albums))", items: []))
        }
        let artists = tracks.compactMap { clean($0.albumArtist) }
        if Set(artists).count > 1 {
            out.append(Issue(rule: Rule.albumArtists, message: "\(Set(artists).count) album artists: \(counted(artists))", items: []))
        }

        // Numbering is judged per album and disc, since one folder can hold several albums or a multi-disc set.
        var groups: [String: [TrackMetadata]] = [:]
        for t in tracks { groups["\(clean(t.album) ?? "")\u{0}\(t.discNumber ?? 1)", default: []].append(t) }
        let multiAlbum = Set(albums).count > 1
        let multiDisc = Set(tracks.map { $0.discNumber ?? 1 }).count > 1
        var missing: [String] = [], duplicates: [Issue] = [], gaps: [Issue] = []
        for key in groups.keys.sorted() {
            let g = groups[key]!
            let label = [multiAlbum ? clean(g[0].album).map { "\"\($0)\"" } : nil, multiDisc ? "disc \(g[0].discNumber ?? 1)" : nil]
                .compactMap { $0 }.joined(separator: ", ")
            let prefix = label.isEmpty ? "" : "\(label): "
            missing += g.filter { $0.trackNumber == nil }.map(name)
            let numbered = g.filter { $0.trackNumber != nil }
            for (n, same) in Dictionary(grouping: numbered, by: { $0.trackNumber! }).sorted(by: { $0.key < $1.key }) where same.count > 1 {
                duplicates.append(Issue(rule: Rule.trackNumberDuplicate, message: "\(prefix)track \(n) on \(same.count) files",
                                        items: same.map(name).sorted()))
            }
            let present = Set(numbered.map { $0.trackNumber! })
            if numbered.count >= 2, let top = present.max(), top > 0 {
                let absent = (1...top).filter { !present.contains($0) }
                if !absent.isEmpty {
                    gaps.append(Issue(rule: Rule.trackNumberGap, message: "\(prefix)no track \(ranges(absent)) (numbers run to \(top))", items: []))
                }
            }
        }
        if !missing.isEmpty {
            out.append(Issue(rule: Rule.trackNumberMissing, message: "\(missing.count) tracks without a track number", items: missing.sorted()))
        }
        out += duplicates + gaps

        let noArtist = tracks.filter { clean($0.artist) == nil }
        if !noArtist.isEmpty {
            out.append(Issue(rule: Rule.missingArtist, message: "\(noArtist.count) tracks without an artist", items: noArtist.map(name).sorted()))
        }
        let noTitle = tracks.filter { clean($0.title) == nil }
        if !noTitle.isEmpty {
            out.append(Issue(rule: Rule.missingTitle, message: "\(noTitle.count) tracks without a title", items: noTitle.map(name).sorted()))
        }

        let rates = tracks.compactMap { $0.format?.sampleRate }.filter { $0 > 0 }.map { SourceFormat.formatRate($0) + " kHz" }
        if Set(rates).count > 1 {
            out.append(Issue(rule: Rule.sampleRates, message: "sample rates: \(counted(rates))", items: []))
        }
        // Lossy codecs have no bit depth.
        let depths = tracks.compactMap { $0.format }.filter { $0.lossless && $0.bitDepth > 0 }.map { "\($0.bitDepth) bit" }
        if Set(depths).count > 1 {
            out.append(Issue(rule: Rule.bitDepths, message: "bit depths: \(counted(depths))", items: []))
        }

        if let rg = replayGain {
            let known = tracks.compactMap { t in rg[t.path].map { (t, $0) } }
            if known.count == tracks.count {
                for (kind, has) in [("track", \RGFlags.track), ("album", \RGFlags.album)] {
                    let with = known.filter { $0.1[keyPath: has] }.count
                    if with > 0, with < known.count {
                        out.append(Issue(rule: Rule.replayGain, message: "\(kind) gain on \(with) of \(known.count) tracks",
                                         items: known.filter { !$0.1[keyPath: has] }.map { name($0.0) }.sorted()))
                    }
                }
            }
        }
        return out
    }

    /// Lints every folder that has indexed tracks. `diskNames` adds names that are not NFC, per folder path.
    public static func analyze(_ tracks: [TrackMetadata], replayGain: [String: RGFlags]? = nil,
                               diskNames: [String: [String]] = [:]) -> LintResult {
        let byFolder = Dictionary(grouping: tracks) { ($0.path as NSString).deletingLastPathComponent }
        var reports: [FolderReport] = []
        var counts: [String: Int] = [:]
        for folder in Set(byFolder.keys).union(diskNames.keys).sorted() {
            var issues = issues(in: byFolder[folder] ?? [], replayGain: replayGain)
            if let bad = diskNames[folder], !bad.isEmpty {
                issues.append(Issue(rule: Rule.nameNotNFC, message: "\(bad.count) names not in NFC on disk", items: bad.sorted()))
            }
            guard !issues.isEmpty else { continue }
            for r in Set(issues.map(\.rule)) { counts[r, default: 0] += 1 }
            reports.append(FolderReport(folder: folder, tracks: byFolder[folder]?.count ?? 0, issues: issues))
        }
        return LintResult(foldersChecked: byFolder.count, tracksChecked: tracks.count, folders: reports, ruleCounts: counts)
    }
}

public enum Render {
    public static func text(_ r: LintResult, showItems: Bool = true) -> String {
        var out: [String] = []
        for f in r.folders {
            out.append("\n\(f.folder)  (\(f.tracks) tracks)")
            for i in f.issues {
                out.append("  [\(i.rule)] \(i.message)")
                if showItems, !i.items.isEmpty { out += i.items.prefix(20).map { "      \($0)" } }
                if showItems, i.items.count > 20 { out.append("      … and \(i.items.count - 20) more") }
            }
        }
        out.append("\n\(r.tracksChecked) tracks in \(r.foldersChecked) folders checked; \(r.folders.count) folders with findings.")
        for (rule, n) in r.ruleCounts.sorted(by: { $0.key < $1.key }) { out.append("  \(rule): \(n) folders") }
        return out.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    public static func json(_ r: LintResult) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? e.encode(r)) ?? Data(), as: UTF8.self)
    }
}
