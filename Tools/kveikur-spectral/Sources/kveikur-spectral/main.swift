import Foundation
import KveikurCore
import SpectralKit

let usage = """
    kveikur-spectral: looks for signs of lossy transcodes, upsampling and padded bit depth in the Kveikur library.
    It measures the signal (long-term average spectrum, effective high-frequency cutoff, low bits of 24-bit samples)
    and reports per album folder, with the evidence and a 0-1 confidence per flag. Flags say "likely": a spectrum
    can't prove where a file came from (a mastering low-pass or an old converter leaves the same edge).
    Nothing is written to the music folders or their tags; results go to
    ~/Library/Application Support/Kveikur/kveikur-spectral/results.json.

    usage: kveikur-spectral [options] [folder or file …]
      folder          limit to these folders or files (default: Kveikur's library roots)
      --json          print results as JSON on stdout (progress goes to stderr)
      --all           list unflagged tracks too (with their cutoff)
      --force         measure again even when the file is unchanged since the last run
      --limit N       stop after N albums that needed work
      --battery       keep going on battery power (default: wait for the charger)
      --fast          normal priority instead of nice 10 / utility
      --dry-run       only list what would be measured; writes nothing
    """

struct Options {
    var json = false
    var all = false
    var force = false
    var limit = Int.max
    var battery = false
    var fast = false
    var dryRun = false
    var paths: [String] = []
}

func parse() -> Options {
    var o = Options()
    var args = CommandLine.arguments.dropFirst()
    while let a = args.popFirst() {
        switch a {
        case "--json": o.json = true
        case "--all": o.all = true
        case "--force": o.force = true
        case "--limit":
            guard let v = args.popFirst(), let n = Int(v) else { print(usage); exit(2) }
            o.limit = n
        case "--battery": o.battery = true
        case "--fast": o.fast = true
        case "--dry-run": o.dryRun = true
        case "-h", "--help": print(usage); exit(0)
        default:
            if a.hasPrefix("-") { print("unknown option \(a)\n"); print(usage); exit(2) }
            o.paths.append(URL(fileURLWithPath: a).standardizedFileURL.path)
        }
    }
    return o
}

let o = parse()

func say(_ s: String) {
    if o.json { FileHandle.standardError.write(Data((s + "\n").utf8)) } else { print(s); fflush(stdout) }
}

struct JSONTrack: Encodable {
    var path: String
    var report: TrackReport?
    var error: String?
}

struct JSONAlbum: Encodable {
    var summary: AlbumSummary
    var tracks: [JSONTrack]
}

func describe(_ r: TrackReport) -> String {
    var parts = ["\(r.codec) \(r.bitDepth > 0 ? "\(r.bitDepth)/" : "")\(SourceFormat.formatRate(r.sampleRate))"]
    parts.append(r.cutoffHz.map { "cutoff \(Detect.khz($0))" } ?? "no cutoff")
    return parts.joined(separator: ", ")
}

func run() {
    let roots = LibraryIndex.roots()
    guard !(o.paths.isEmpty ? roots : o.paths).isEmpty else {
        say("No folders: add music folders in Kveikur first, or pass them as arguments.")
        exit(1)
    }
    let all: [IndexedTrack]
    do { all = try LibraryIndex.readTracks() } catch {
        say("Can't read Kveikur's library index (\(error.localizedDescription)). Open Kveikur once so it scans the folders.")
        exit(1)
    }
    let albums = LibraryIndex.group(LibraryIndex.select(all, roots: roots, limits: o.paths))
    say("\(albums.reduce(0) { $0 + $1.tracks.count }) tracks in \(albums.count) albums.")

    var results = ResultsFile.load()
    var worked = 0
    var stats: [String: Int] = [:]
    var jsonAlbums: [JSONAlbum] = []
    var lastSave = Date()

    for (key, members) in albums {
        var todo: [(IndexedTrack, Double, Int64)] = []
        var reports: [(String, TrackReport?, String?)] = []
        for t in members {
            guard let s = LibraryIndex.fileStamp(t.path) else {
                reports.append((t.path, nil, "missing"))
                continue
            }
            if !o.force, let r = results.current(t.path, mtime: s.mtime, size: s.size) {
                reports.append((t.path, r, nil))
                stats["tracks up to date", default: 0] += 1
            } else {
                todo.append((t, s.mtime, s.size))
            }
        }
        let name = (key as NSString).lastPathComponent
        if !todo.isEmpty {
            if worked >= o.limit { continue }
            worked += 1
            if o.dryRun {
                say("\(name): would measure \(todo.count) tracks")
                continue
            }
            for (t, mtime, size) in todo {
                while !o.battery, Power.onBattery() {
                    say("On battery; waiting for the charger (or rerun with --battery).")
                    Thread.sleep(forTimeInterval: 60)
                }
                do {
                    let r = try Detect.analyze(url: URL(fileURLWithPath: t.path), codec: t.codec, lossless: t.lossless,
                                               bitDepth: t.bitDepth > 0 ? t.bitDepth : nil)
                    results.tracks[t.path] = ResultsFile.Entry(mtime: mtime, size: size, report: r)
                    reports.append((t.path, r, nil))
                    stats["tracks measured", default: 0] += 1
                    // Long albums shouldn't be lost to a Ctrl-C.
                    if Date().timeIntervalSince(lastSave) > 20 { try? results.save(); lastSave = Date() }
                } catch {
                    reports.append((t.path, nil, error.localizedDescription))
                    stats["tracks failed", default: 0] += 1
                }
            }
            do { try results.save() } catch { say("Can't save results: \(error.localizedDescription)") }
        }
        guard !o.dryRun else { continue }

        reports.sort { $0.0 < $1.0 }
        let ok = reports.compactMap(\.1)
        let summary = AlbumSummary(folder: key, reports: ok)
        for r in ok { for f in r.flags { stats["flag: \(f.kind.rawValue)", default: 0] += 1 } }
        if o.json {
            jsonAlbums.append(JSONAlbum(summary: summary, tracks: reports.map { JSONTrack(path: $0.0, report: $0.1, error: $0.2) }))
        }
        let flagged = reports.filter { !($0.1?.flags.isEmpty ?? true) }
        if flagged.isEmpty && !o.all && reports.allSatisfy({ $0.2 == nil }) { continue }
        say("\(name)  (\(summary.tracks) tracks, \(summary.flaggedTracks) flagged" +
            (summary.medianCutoffHz.map { ", median cutoff \(Detect.khz($0))" } ?? "") + ")")
        for (path, r, err) in reports {
            let file = (path as NSString).lastPathComponent
            if let err { say("  \(file): \(err)"); continue }
            guard let r else { continue }
            if r.flags.isEmpty {
                if o.all { say("  \(file): \(describe(r))" + (r.note.map { "; \($0)" } ?? "")) }
                continue
            }
            say("  \(file): \(describe(r))")
            for f in r.flags {
                say(String(format: "      %@ (confidence %.2f): %@", f.kind.rawValue.replacingOccurrences(of: "-", with: " "), f.confidence, f.evidence))
            }
        }
    }

    if o.json {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(jsonAlbums) { print(String(decoding: d, as: UTF8.self)) }
    }
    say("\nDone.")
    for (k, v) in stats.sorted(by: { $0.key < $1.key }) { say("  \(k): \(v)") }
}

if !o.fast {
    setpriority(PRIO_PROCESS, 0, 10)
}
signal(SIGINT) { _ in
    FileHandle.standardError.write(Data("\nStopped; rerun to continue where it left off (measured tracks are kept).\n".utf8))
    exit(130)
}
// Utility QoS keeps the work on efficiency cores and out of the way of playback.
let done = DispatchSemaphore(value: 0)
let worker = Thread {
    run()
    done.signal()
}
worker.qualityOfService = o.fast ? .userInitiated : .utility
worker.stackSize = 8 << 20
worker.start()
done.wait()
