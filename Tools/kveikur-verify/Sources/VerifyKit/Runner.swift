import Foundation
import KveikurCore

public struct Candidate: Equatable, Sendable {
    public var path: String
    public var mtime: Double
    public var size: Int64
}

/// Finished files, keyed by path; an entry is reused while mtime and size stay the same.
public struct VerifyState: Codable {
    public struct Entry: Codable, Equatable {
        public var mtime: Double
        public var size: Int64
        public var result: FileResult
    }

    public var files: [String: Entry] = [:]

    public init() {}

    public static func defaultURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kveikur/kveikur-verify/state.json")
    }

    public static func load(_ url: URL) -> VerifyState {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(VerifyState.self, from: $0) } ?? VerifyState()
    }

    public func save(to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    public func cached(_ c: Candidate) -> FileResult? {
        guard let e = files[c.path], e.mtime == c.mtime, e.size == c.size else { return nil }
        return e.result
    }
}

public enum Walker {
    /// Audio files and cue sheets below the given roots (a root may also be a single file), in path order.
    public static func scan(_ roots: [String]) -> (audio: [Candidate], cues: [URL]) {
        var audio: [Candidate] = []
        var cues: [URL] = []
        let fm = FileManager.default
        func add(_ url: URL) {
            if CueFolders.isSheet(url) { cues.append(url); return }
            guard AudioFiles.isAudio(url),
                  let a = try? fm.attributesOfItem(atPath: url.path), (a[.type] as? FileAttributeType) == .typeRegular else { return }
            audio.append(Candidate(path: url.path, mtime: (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                                   size: (a[.size] as? NSNumber)?.int64Value ?? 0))
        }
        for root in roots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root, isDirectory: &isDir) else { continue }
            if !isDir.boolValue { add(URL(fileURLWithPath: root)); continue }
            let e = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            while let u = e?.nextObject() as? URL { add(u) }
        }
        return (audio.sorted { $0.path < $1.path }, cues.sorted { $0.path < $1.path })
    }
}

public struct CueProblem: Equatable {
    public var sheet: String
    public var missing: [String]
}

public enum CueCheck {
    /// Sheets that name an image file which isn't on disk (the app's own lookup, so "image.wav" for "image.flac" counts as found).
    public static func problems(_ sheets: [URL]) -> [CueProblem] {
        sheets.compactMap { url in
            let missing = CueSheet.referencedImages(at: url)?.filter { $0.file == nil }.map(\.name) ?? []
            return missing.isEmpty ? nil : CueProblem(sheet: url.path, missing: missing)
        }
    }
}

public final class Runner {
    public var onBattery: () -> Bool
    public var sleep: (TimeInterval) -> Void
    public var log: (String) -> Void
    public var check: (URL) -> FileResult
    public var allowBattery = false
    public var saveEvery = 10

    public init(onBattery: @escaping () -> Bool = { false }, sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                log: @escaping (String) -> Void = { print($0); fflush(stdout) },
                check: @escaping (URL) -> FileResult = FileChecker.check) {
        self.onBattery = onBattery
        self.sleep = sleep
        self.log = log
        self.check = check
    }

    /// Files that still need a check: new or changed since the state was written.
    public func pending(_ files: [Candidate], state: VerifyState, recheck: Bool) -> [Candidate] {
        recheck ? files : files.filter { state.cached($0) == nil }
    }

    /// Checks `files` one at a time and returns how many were checked. `stop` is polled between files.
    @discardableResult
    public func run(_ files: [Candidate], state: inout VerifyState, saveTo url: URL?, stop: () -> Bool) -> Int {
        var done = 0
        for (n, c) in files.enumerated() {
            if stop() { break }
            while !allowBattery, onBattery(), !stop() {
                log("On battery; waiting for the charger (or rerun with --battery).")
                sleep(60)
            }
            if stop() { break }
            let r = check(URL(fileURLWithPath: c.path))
            state.files[c.path] = VerifyState.Entry(mtime: c.mtime, size: c.size, result: r)
            done += 1
            if r.kind.isBroken { log("[\(n + 1)/\(files.count)] \(r.kind.rawValue): \(c.path): \(r.detail)") }
            if let url, done % saveEvery == 0 { state.save(to: url) }
        }
        if let url { state.save(to: url) }
        return done
    }
}

public enum Report {
    public static func render(files: [Candidate], state: VerifyState, cues: [CueProblem], interrupted: Bool = false) -> String {
        var by: [Kind: [(String, String)]] = [:]
        var unchecked = 0
        for c in files {
            guard let r = state.cached(c) else { unchecked += 1; continue }
            by[r.kind, default: []].append((c.path, r.detail))
        }
        var out: [String] = []
        func section(_ title: String, _ items: [String]) {
            guard !items.isEmpty else { return }
            out.append("\n\(title) (\(items.count))")
            out += items.map { "  \($0)" }
        }
        func list(_ k: Kind) -> [String] { by[k, default: []].map { $1.isEmpty ? $0 : "\($0): \($1)" } }
        section("Corrupt: FLAC MD5 mismatch", list(.corrupt))
        section("Decode errors", list(.decodeError))
        section("Truncated", list(.truncated))
        section("Missing CUE images", cues.map { "\($0.sheet): \($0.missing.joined(separator: ", "))" })
        section("No checksum (FLAC without MD5, decoded fine)", list(.noChecksum))
        let ok = by[.verified, default: []].count + by[.decoded, default: []].count
        out.append("\nOK: \(ok) (\(by[.verified, default: []].count) FLAC verified by MD5, \(by[.decoded, default: []].count) decoded cleanly)")
        if unchecked > 0 { out.append("Not checked yet: \(unchecked)") }
        if interrupted { out.append("Stopped early; rerun to continue where it left off.") }
        out.append("Files: \(files.count)")
        return out.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    /// Non-zero when something is corrupt or broken.
    public static func exitCode(files: [Candidate], state: VerifyState, cues: [CueProblem]) -> Int32 {
        let broken = files.contains { state.cached($0)?.kind.isBroken ?? false }
        return broken || !cues.isEmpty ? 1 : 0
    }
}
