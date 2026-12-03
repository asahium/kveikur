import AppKit
import Foundation
import KveikurCore
import LoudnessKit

let usage = """
    kveikur-loudness: EBU R128 / ITU-R BS.1770-4 loudness, sample peak and true peak for the Kveikur library,
    per track and per album (one folder, or one CUE sheet), with ReplayGain 2.0 gains (-18 LUFS).
    Track gain and peak go to Kveikur's own cache (replaygain.json), so the app doesn't measure at play time;
    everything, album values included, goes to ~/Library/Application Support/Kveikur/kveikur-loudness/results.json.
    Nothing is written to the music folders or their tags.

    usage: kveikur-loudness [options] [folder or file …]
      folder          limit to these folders or files (default: Kveikur's library roots)
      --json          print results as JSON on stdout (progress goes to stderr)
      --no-app-cache  don't write replaygain.json (the app only reads it at launch; quit the app before a run to keep entries)
      --force         measure again even when the file is unchanged since the last run
      --limit N       stop after N albums that needed work
      --battery       keep going on battery power (default: wait for the charger)
      --fast          normal priority instead of nice 10 / utility
      --dry-run       only list what would be measured; writes nothing
    """

struct Options {
    var json = false
    var appCache = true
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
        case "--no-app-cache": o.appCache = false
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

func fmt(_ v: Double?, _ f: String = "%.1f") -> String { v.map { String(format: f, $0) } ?? "n/a" }

struct JSONTrack: Encodable {
    var path: String
    var lufs: Double?
    var replayGainDB: Double?
    var samplePeakDBFS: Double
    var truePeakDBTP: Double
    var seconds: Double
}

struct JSONAlbum: Encodable {
    var folder: String
    var lufs: Double?
    var replayGainDB: Double?
    var samplePeakDBFS: Double
    var truePeakDBTP: Double
    var tracks: [JSONTrack]
}

func run() {
    let roots = LibraryIndex.roots()
    let scope = o.paths.isEmpty ? roots : o.paths
    guard !scope.isEmpty else {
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

    func jsonTrack(_ path: String, _ t: ResultsFile.Track) -> JSONTrack {
        JSONTrack(path: path, lufs: t.lufs, replayGainDB: t.replayGainDB, samplePeakDBFS: Loudness.dB(t.samplePeak),
                  truePeakDBTP: Loudness.dB(t.truePeak), seconds: t.seconds)
    }

    for (key, members) in albums {
        // Stamps of the files as they are now.
        var stamps: [(path: String, mtime: Double, size: Int64)] = []
        for t in members {
            if let s = LibraryIndex.fileStamp(t.path) { stamps.append((t.path, s.mtime, s.size)) } else {
                say("  missing: \(t.path)")
                stats["missing", default: 0] += 1
            }
        }
        guard !stamps.isEmpty else { continue }
        let signature = ResultsFile.signature(stamps)
        let name = (key as NSString).lastPathComponent

        if !o.force, let a = results.albums[key], a.signature == signature,
           stamps.allSatisfy({ results.isCurrent($0.path, mtime: $0.mtime, size: $0.size) }) {
            stats["albums up to date", default: 0] += 1
            if o.json {
                jsonAlbums.append(JSONAlbum(folder: key, lufs: a.lufs, replayGainDB: a.replayGainDB, samplePeakDBFS: Loudness.dB(a.samplePeak),
                                            truePeakDBTP: Loudness.dB(a.truePeak), tracks: stamps.compactMap { s in results.tracks[s.path].map { jsonTrack(s.path, $0) } }))
            }
            continue
        }
        guard worked < o.limit else { break }
        worked += 1
        if o.dryRun {
            say("\(name): would measure \(stamps.count) tracks")
            continue
        }

        var measured: [(path: String, m: TrackMeasurement)] = []
        var failed = false
        say("\(name)")
        for (i, s) in stamps.enumerated() {
            while !o.battery, Power.onBattery() {
                say("On battery; waiting for the charger (or rerun with --battery).")
                Thread.sleep(forTimeInterval: 60)
            }
            do {
                let m = try Loudness.measure(url: URL(fileURLWithPath: s.path))
                measured.append((s.path, m))
                say(String(format: "  %02d %@  %@ LUFS  RG %@ dB  peak %.1f dBFS  true peak %.1f dBTP", i + 1,
                           (s.path as NSString).lastPathComponent, fmt(m.lufs), fmt(m.replayGainDB, "%+.1f"),
                           Loudness.dB(m.samplePeak), Loudness.dB(m.truePeak)))
                stats["tracks measured", default: 0] += 1
            } catch {
                say("  \((s.path as NSString).lastPathComponent): \(error.localizedDescription)")
                stats["tracks failed", default: 0] += 1
                failed = true
            }
        }

        var cache: [String: AppReplayGainCache.Entry] = [:]
        for (path, m) in measured {
            let s = stamps.first { $0.path == path }!
            results.tracks[path] = ResultsFile.Track(mtime: s.mtime, size: s.size, lufs: m.lufs, samplePeak: m.samplePeak,
                                                     truePeak: m.truePeak, seconds: m.seconds, replayGainDB: m.replayGainDB)
            // The app clamps the gain with this peak; the true peak is the safer bound against inter-sample clipping.
            if let g = m.replayGainDB { cache[path] = .init(mtime: s.mtime, gain: Float(g), peak: m.truePeak) }
        }
        // An album with a failed track has no honest album value; it is measured again on the next run.
        if !failed, !measured.isEmpty {
            let a = Loudness.album(measured.map(\.m))
            results.albums[key] = ResultsFile.Album(signature: signature, lufs: a.lufs, samplePeak: a.samplePeak,
                                                    truePeak: a.truePeak, replayGainDB: a.replayGainDB)
            say(String(format: "  album: %@ LUFS  RG %@ dB  peak %.1f dBFS  true peak %.1f dBTP", fmt(a.lufs), fmt(a.replayGainDB, "%+.1f"),
                       Loudness.dB(a.samplePeak), Loudness.dB(a.truePeak)))
            stats["albums measured", default: 0] += 1
            if o.json {
                jsonAlbums.append(JSONAlbum(folder: key, lufs: a.lufs, replayGainDB: a.replayGainDB, samplePeakDBFS: Loudness.dB(a.samplePeak),
                                            truePeakDBTP: Loudness.dB(a.truePeak), tracks: measured.compactMap { p in results.tracks[p.path].map { jsonTrack(p.path, $0) } }))
            }
        }
        do { try results.save() } catch { say("Can't save results: \(error.localizedDescription)") }
        if o.appCache, !cache.isEmpty {
            do { try AppReplayGainCache.merge(cache) } catch { say("Can't update the app's cache: \(error.localizedDescription)") }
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

// The app rewrites replaygain.json from memory when it measures a track, which would drop what this run adds.
if o.appCache, !o.dryRun, !NSRunningApplication.runningApplications(withBundleIdentifier: "dev.kveikur.player").isEmpty {
    FileHandle.standardError.write(Data("Kveikur is running: quit it first so the results reach its ReplayGain cache, or pass --no-app-cache.\n".utf8))
    exit(1)
}

if !o.fast {
    setpriority(PRIO_PROCESS, 0, 10)
}
signal(SIGINT) { _ in
    FileHandle.standardError.write(Data("\nStopped; rerun to continue where it left off (finished albums are kept).\n".utf8))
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
