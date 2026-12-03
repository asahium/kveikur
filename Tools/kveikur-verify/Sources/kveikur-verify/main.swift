import Foundation
import IOKit.ps
import VerifyKit

let usage = """
    kveikur-verify: checks the integrity of the audio files in the Kveikur library. Report only; nothing is written
    to the music folders.

    FLAC is decoded completely and the MD5 of the samples is compared with the one in STREAMINFO. Every format is
    decoded to the end and checked for decode errors and truncation. CUE sheets are checked for a missing image file.
    Results are remembered per file (path, mtime, size) in ~/Library/Application Support/Kveikur/kveikur-verify/,
    so a rerun, also after Ctrl-C, only checks new or changed files. The report goes to stdout and to
    ~/Library/Logs/Kveikur/kveikur-verify-report.txt.

    usage: kveikur-verify [options] [folder or file …]
      folder          limit to these folders or files (default: Kveikur's library roots)
      --recheck       ignore remembered results and check everything again
      --battery       keep going on battery power (default: wait for the charger)
      --fast          normal priority instead of nice 10 / utility
      --dry-run       only list the files that would be checked
      --state PATH    use another state file

    exit code: 0 all fine, 1 something is corrupt, undecodable, truncated or a CUE image is missing, 130 stopped.
    """

var folders: [String] = []
var recheck = false, battery = false, fast = false, dryRun = false
var stateURL = VerifyState.defaultURL()
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    switch a {
    case "--recheck": recheck = true
    case "--battery": battery = true
    case "--fast": fast = true
    case "--dry-run": dryRun = true
    case "--state":
        guard let v = args.popFirst() else { print(usage); exit(2) }
        stateURL = URL(fileURLWithPath: v)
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

let prefs = UserDefaults(suiteName: "dev.kveikur.player")
let roots = folders.isEmpty ? (prefs?.stringArray(forKey: "libraryRoots") ?? []) : folders
guard !roots.isEmpty else {
    print("No folders: add music folders in Kveikur first, or pass them as arguments.")
    exit(1)
}
for r in roots where !FileManager.default.fileExists(atPath: r) { print("Warning: \(r) does not exist.") }
if !fast { setpriority(PRIO_PROCESS, 0, 10) }

let (files, sheets) = Walker.scan(roots)
var state = VerifyState.load(stateURL)
let runner = Runner(onBattery: onBattery)
runner.allowBattery = battery
let todo = runner.pending(files, state: state, recheck: recheck)
print("\(files.count) audio files and \(sheets.count) CUE sheets in \(roots.count) folder(s); \(todo.count) to check, \(files.count - todo.count) already done.")

if dryRun {
    for c in todo { print(c.path) }
    exit(0)
}

var stopped = false
signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler {
    if stopped { exit(130) }
    stopped = true
    print("\nStopping after the current file; Ctrl-C again to quit at once (up to 10 results are lost).")
}
sigint.resume()

let finished = DispatchSemaphore(value: 0)
// Utility QoS so the decoding stays out of the way of the foreground.
let worker = Thread {
    runner.run(todo, state: &state, saveTo: stateURL, stop: { stopped })
    finished.signal()
}
worker.qualityOfService = .utility
worker.stackSize = 1 << 24
worker.start()
Thread.detachNewThread {
    finished.wait()
    DispatchQueue.main.async {
        let cues = CueCheck.problems(sheets)
        let report = Report.render(files: files, state: state, cues: cues, interrupted: stopped)
        print("\n" + report)
        let log = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Kveikur/kveikur-verify-report.txt")
        try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (report + "\n").write(to: log, atomically: true, encoding: .utf8)
        exit(stopped ? 130 : Report.exitCode(files: files, state: state, cues: cues))
    }
}
dispatchMain()
