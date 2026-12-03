import Foundation
import IOKit.ps
import KveikurCore
import TagCheckKit

let usage = """
    kveikur-tagcheck: lints the Kveikur library index, folder by folder. Report only; nothing is written to the
    music folders and the index is opened read-only.

    Per album folder: more than one album name or album artist, missing, duplicate or skipped track numbers,
    tracks without artist or title, mixed sample rates or bit depths, and with --replaygain also partial ReplayGain
    tags. Per file: names that are not NFC on disk. Open Kveikur once first so the index is current.

    usage: kveikur-tagcheck [options] [folder or file …]
      folder          limit to these folders or files (default: Kveikur's library roots)
      --json          machine-readable output
      --replaygain    also read the tags of every file for the ReplayGain check (slow; results are remembered per
                      path, mtime and size in ~/Library/Application Support/Kveikur/kveikur-tagcheck/, so a
                      rerun, also after Ctrl-C, only reads new or changed files)
      --all-names     check the names of every file for NFC, not just audio files and cue sheets
      --battery       with --replaygain: keep going on battery power (default: wait for the charger)
      --fast          normal priority instead of nice 10 / utility
      --dry-run       only list the folders that would be checked
      --index PATH    read another index file

    The report also goes to ~/Library/Logs/Kveikur/kveikur-tagcheck-report.txt (.json with --json).
    """

var folders: [String] = []
var allNames = false, json = false, replayGain = false, battery = false, fast = false, dryRun = false
var indexURL = LibraryStore.defaultURL()
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    switch a {
    case "--json": json = true
    case "--all-names": allNames = true
    case "--replaygain": replayGain = true
    case "--battery": battery = true
    case "--fast": fast = true
    case "--dry-run": dryRun = true
    case "--index":
        guard let v = args.popFirst() else { print(usage); exit(2) }
        indexURL = URL(fileURLWithPath: v)
    case "-h", "--help": print(usage); exit(0)
    default:
        if a.hasPrefix("-") { print("unknown option \(a)\n"); print(usage); exit(2) }
        folders.append(URL(fileURLWithPath: a).standardizedFileURL.path)
    }
}

func onBattery() -> Bool {
    guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
    return type == kIOPSBatteryPowerValue
}

func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

nonisolated(unsafe) var stopped = false
signal(SIGINT) { _ in
    if stopped { _exit(130) }
    stopped = true
}

let prefs = UserDefaults(suiteName: "dev.kveikur.player")
let roots = folders.isEmpty ? (prefs?.stringArray(forKey: "libraryRoots") ?? []) : folders
guard !roots.isEmpty else {
    log("No folders: add music folders in Kveikur first, or pass them as arguments.")
    exit(1)
}
if !fast { setpriority(PRIO_PROCESS, 0, 10) }

let all: [TrackMetadata]
do { all = try IndexReader.read(indexURL) } catch {
    log("\(error)\nOpen Kveikur once so it scans the folders.")
    exit(1)
}
let tracks = IndexReader.filter(all, roots: roots)
let trackFolders = Set(tracks.map { ($0.path as NSString).deletingLastPathComponent })
log("\(tracks.count) indexed tracks in \(trackFolders.count) folders under \(roots.count) root(s).")

var cache = RGCache.load(RGCache.defaultURL())
if dryRun {
    for f in trackFolders.sorted() { print(f) }
    if replayGain {
        log("\(tracks.count - cache.current(for: tracks).count) files would be read for ReplayGain tags.")
    }
    exit(0)
}

let allFilesFlag = allNames, doRG = replayGain, onBat = battery, asJSON = json, startCache = cache
let status: Int32 = await Task.detached(priority: fast ? .medium : .utility) { () -> Int32 in
    var cache = startCache
    var rg: [String: RGFlags]?
    if doRG {
        let read = await ReplayGainScan.run(
            tracks, cache: &cache, saveTo: RGCache.defaultURL(),
            read: { await MetadataReader.allTags($0.url) },
            wait: {
                while !onBat, onBattery(), !stopped {
                    log("On battery; waiting for the charger (or rerun with --battery).")
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                }
            },
            stop: { stopped })
        log("Read ReplayGain tags of \(read) files.")
        if stopped { log("Stopped; rerun to continue where it left off."); return 130 }
        rg = cache.current(for: tracks)
    }
    let result = Lint.analyze(tracks, replayGain: rg, diskNames: DiskNames.scan(folders: trackFolders, roots: roots, allFiles: allFilesFlag))
    let text = asJSON ? Render.json(result) : Render.text(result)
    print(text)
    let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/Kveikur")
    try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    try? (text + "\n").write(to: logs.appendingPathComponent("kveikur-tagcheck-report.\(asJSON ? "json" : "txt")"), atomically: true, encoding: .utf8)
    return 0
}.value
exit(status)
