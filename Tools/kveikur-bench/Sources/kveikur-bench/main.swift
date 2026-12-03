import AppKit
import CoreAudio
import Darwin
import Foundation
import KveikurCore

let usage = """
usage: kveikur-bench core [--check]
       kveikur-bench energy [--seconds N] [--label NAME]
       kveikur-bench energy --guided [--seconds N]
       kveikur-bench energy --auto [--seconds N]
       kveikur-bench profile [--seconds N]

core     synthetic benchmarks of the core (10k plays, 20k tracks, 10k files); --check exits 1 over budget
energy   CPU, wake-ups and energy of the running Kveikur from the kernel's per-process counters
         --guided  asks you to switch states; --auto quits and relaunches Kveikur and switches them itself
         (backs up and restores its preferences). Results go to ~/Library/Logs/Kveikur/energy.csv.
profile  relaunches Kveikur like --auto, plays with the window visible and saves a `sample` call-tree report
"""

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

switch args.first {
case "core":
    exit(await Core.run(check: args.contains("--check")) ? 0 : 1)
case "energy":
    let seconds = option("--seconds").flatMap(Double.init) ?? 60
    if args.contains("--auto") {
        exit(Energy.auto(seconds: seconds) ? 0 : 1)
    } else if args.contains("--guided") {
        exit(Energy.guided(seconds: seconds) ? 0 : 1)
    } else {
        exit(Energy.measure(seconds: seconds, label: option("--label") ?? "current") != nil ? 0 : 1)
    }
case "profile":
    exit(Energy.profile(seconds: option("--seconds").flatMap(Double.init) ?? 15) ? 0 : 1)
default:
    print(usage)
    exit(args.isEmpty ? 1 : 0)
}

// MARK: - Core benchmarks

enum Core {
    struct Result {
        let name: String
        let ms: Double
        let budget: Double
    }

    static func time(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    static func run(check: Bool) async -> Bool {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("kveikur-bench-\(UUID())", isDirectory: true)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        var results: [Result] = []
        func record(_ name: String, budget: Double, _ ms: Double) {
            results.append(Result(name: name, ms: ms, budget: budget))
            print(name.padding(toLength: 52, withPad: " ", startingAt: 0)
                  + String(format: "%9.1f ms   budget %7.0f ms   ", ms, budget) + (ms <= budget ? "ok" : "OVER"))
        }

        // Shared state: 20k indexed tracks, 10k plays from another device.
        guard let library = try? LibraryStore(url: tmp.appendingPathComponent("library.sqlite")) else { return false }
        var tracks: [TrackMetadata] = []
        for i in 0..<20_000 {
            var m = TrackMetadata(path: "/M/a\(i / 12)/\(i).flac", mtime: 1, size: 1)
            m.artist = "Artist \(i / 120)"; m.album = "Album \(i / 12)"; m.title = "Title \(i)"; m.duration = 200
            tracks.append(m)
        }
        library.upsert(tracks)
        var remote = UserState()
        remote.history = (0..<10_000).map { i in
            let m = tracks[(i * 7) % tracks.count]
            return PlaybackEvent(trackID: TrackIdentity.trackID(m)!, startedAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(i) * 200),
                                 listenedDuration: 100, deviceID: "phone")
        }
        let shared = tmp.appendingPathComponent("shared")
        let phone = UserStateStore(folder: shared, deviceID: "phone")
        record("shared state: merge 10k plays", budget: 1_000, time { try? phone.merge(remote) })
        let mac = UserStateStore(folder: tmp.appendingPathComponent("local"), deviceID: "mac", sharedFolder: shared)
        record("shared state: snapshot before loading (main thread)", budget: 5, time { _ = mac.snapshot() })
        record("shared state: first refresh, 10k shared plays", budget: 1_500, time { mac.refresh() })
        record("shared state: refresh with nothing new", budget: 20, time { mac.refresh() })
        let history = mac.snapshot().history
        record("history: import 10k plays from another device", budget: 1_000, time { library.importPlaybackEvents(history, excludingDevice: "mac") })
        record("history: import again, nothing new", budget: 300, time { library.importPlaybackEvents(history, excludingDevice: "mac") })
        let ids = (0..<50).map { TrackIdentity.trackID(tracks[$0 * 300])! }
        record("playlists: resolve 50 tracks in 20k", budget: 500, time {
            let index = library.trackIndex()
            for id in ids { _ = index.metadata(for: id) }
        })

        // Library scans: 200 artists × 5 albums × 10 files.
        let root = tmp.appendingPathComponent("Music", isDirectory: true).standardizedFileURL
        for a in 0..<200 { for b in 0..<5 {
            let dir = root.appendingPathComponent("Artist \(a)/Album \(b)")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for t in 0..<10 { fm.createFile(atPath: dir.appendingPathComponent("\(t).mp3").path, contents: Data([0])) }
        }}
        guard let store = try? LibraryStore(url: tmp.appendingPathComponent("scan.sqlite")) else { return false }
        let scanner = LibraryScanner(store: store)
        func scan(_ start: (LibraryScanner) -> Void) async -> Double {
            let begin = ContinuousClock.now
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                scanner.onFinished = { done.resume() }
                start(scanner)
            }
            let d = ContinuousClock.now - begin
            return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        }
        record("scan: first index of 10k files", budget: 15_000, await scan { $0.scan(roots: [root]) })
        record("scan: full rescan, nothing changed", budget: 3_000, await scan { $0.scan(roots: [root]) })
        let album = root.appendingPathComponent("Artist 7/Album 2")
        fm.createFile(atPath: album.appendingPathComponent("new.mp3").path, contents: Data([0]))
        record("scan: rescan of the one changed album", budget: 100, await scan { $0.scan(directories: [(album.path, root.path)]) })

        let over = results.filter { $0.ms > $0.budget }
        if !over.isEmpty { print("\(over.count) over budget") }
        return !check || over.isEmpty
    }
}

// MARK: - Energy

enum Energy {
    static let bundleID = "dev.kveikur.player"
    static let csv = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Kveikur/energy.csv")

    struct Counters {
        var cpuNs: UInt64, idleWakeups: UInt64, interruptWakeups: UInt64, energyNj: UInt64

        init?(pid: pid_t) {
            var info = rusage_info_v6()
            let status = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
            }
            guard status == 0 else { return nil }
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            cpuNs = (info.ri_user_time + info.ri_system_time) * UInt64(timebase.numer) / UInt64(timebase.denom)
            idleWakeups = info.ri_pkg_idle_wkups
            interruptWakeups = info.ri_interrupt_wkups
            energyNj = info.ri_energy_nj
        }
    }

    static var app: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    /// A playing state counts only if audio ran for the whole window (a queue can end mid-run).
    static func measurePlaying(seconds: Double, label: String) -> Bool {
        if !outputRunning() { send("playPause"); Thread.sleep(forTimeInterval: 3) }
        guard outputRunning() else {
            print("\(label): playback is not running (queue ended?), skipped")
            return false
        }
        return measure(seconds: seconds, label: label, requirePlaying: true) != nil
    }

    @discardableResult
    static func measure(seconds: Double, label: String, requirePlaying: Bool = false) -> [Double]? {
        guard let pid = app?.processIdentifier, let a = Counters(pid: pid) else {
            fputs("Kveikur is not running\n", stderr)
            return nil
        }
        Thread.sleep(forTimeInterval: seconds)
        guard let b = Counters(pid: pid) else {
            fputs("Kveikur quit during the measurement\n", stderr)
            return nil
        }
        if requirePlaying, !outputRunning() {
            print("\(label): playback stopped during the window, not counted")
            return nil
        }
        let row = [Double(b.cpuNs - a.cpuNs) / 1e9 / seconds * 100,
                   Double(b.idleWakeups - a.idleWakeups) / seconds,
                   Double(b.interruptWakeups - a.interruptWakeups) / seconds,
                   Double(b.energyNj - a.energyNj) / 1e6 / seconds]
        print(label.padding(toLength: 18, withPad: " ", startingAt: 0)
              + String(format: "cpu %6.2f%%   idle wake-ups %6.1f/s   interrupt wake-ups %7.1f/s   energy %7.2f mW",
                       row[0], row[1], row[2], row[3]))
        append(label: label, seconds: seconds, row: row)
        return row
    }

    static func append(label: String, seconds: Double, row: [Double]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: csv.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: csv.path) {
            fm.createFile(atPath: csv.path, contents: Data("date,version,label,seconds,cpu_percent,idle_wakeups_per_s,interrupt_wakeups_per_s,energy_mw\n".utf8))
        }
        let version = app?.bundleURL.flatMap { Bundle(url: $0)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String } ?? "?"
        let line = "\(ISO8601DateFormatter().string(from: Date())),\(version),\(label),\(seconds)," + row.map { String(format: "%.3f", $0) }.joined(separator: ",") + "\n"
        if let h = try? FileHandle(forWritingTo: csv) {
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        }
    }

    static func guided(seconds: Double) -> Bool {
        let steps = [("paused", "Pause playback, keep the window visible."),
                     ("playing", "Start playback, keep the window visible."),
                     ("playing-hidden", "Keep playing, hide the window (⌘H)."),
                     ("paused-sync", "Pause, turn Settings → Sync on, close Settings.")]
        for (label, prompt) in steps {
            print("\(prompt) Press Return when ready… ", terminator: "")
            _ = readLine()
            settle(paused: label.hasPrefix("paused"))
            guard measure(seconds: seconds, label: label) != nil else { return false }
        }
        print("Saved to \(csv.path)")
        return true
    }

    /// Paused states wait for the engine to stop (20 s after a pause, PlayerController).
    static func settle(paused: Bool) {
        Thread.sleep(forTimeInterval: paused ? 25 : 8)
    }

    /// Plays with the window visible and writes a `sample` report next to energy.csv.
    static func profile(seconds: Double) -> Bool {
        session { appURL in
            guard launch(appURL) else { return false }
            Thread.sleep(forTimeInterval: 30)
            guard play(), let pid = app?.processIdentifier else { return false }
            let report = csv.deletingLastPathComponent().appendingPathComponent("profile-\(Int(Date().timeIntervalSince1970)).txt")
            let ok = shell("/usr/bin/sample", "\(pid)", "\(Int(seconds))", "-mayDie", "-file", report.path)
            _ = measure(seconds: seconds, label: "profile-playing")
            send("playPause")
            print("Sample report: \(report.path)")
            return ok
        }
    }

    /// Quits Kveikur, backs up its preferences, runs `body`, then restores them exactly and relaunches it normally.
    /// Refuses while any audio plays: it quits Kveikur and plays and pauses on its own.
    static func session(_ body: (URL) -> Bool) -> Bool {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            fputs("Kveikur is not installed\n", stderr)
            return false
        }
        guard !outputRunning() else {
            fputs("Audio is playing; this would interrupt it. Pause everything and run again.\n", stderr)
            return false
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let backup = FileManager.default.temporaryDirectory.appendingPathComponent("kveikur-prefs-\(UUID()).plist")
        guard shell("/usr/bin/defaults", "export", bundleID, backup.path) else { return false }
        let syncFolder = DeviceSync.defaultFolder
        let hadSyncFolder = syncFolder.map { FileManager.default.fileExists(atPath: $0.path) } ?? true
        defer {
            quit()
            // import adds keys but keeps ones the backup lacks (syncEnabled), so clear the domain first.
            _ = shell("/usr/bin/defaults", "delete", bundleID)
            _ = shell("/usr/bin/defaults", "import", bundleID, backup.path)
            if !hadSyncFolder, let syncFolder { try? FileManager.default.removeItem(at: syncFolder) }
            _ = shell("/usr/bin/open", "-a", appURL.path)
            print("Preferences restored, Kveikur relaunched normally.")
        }
        quit()
        _ = shell("/usr/bin/defaults", "write", bundleID, "syncEnabled", "-bool", "false")
        return body(appURL)
    }

    static func auto(seconds: Double) -> Bool {
        let ok = session { appURL in
            var ok = true
            guard launch(appURL) else { return false }
            print("Letting the launch scan finish…")
            Thread.sleep(forTimeInterval: 45)
            // Same inspector tab every run, so rows compare; Analysis has its own state.
            send("tabOutput"); Thread.sleep(forTimeInterval: 1)
            ok = ok && measure(seconds: seconds, label: "paused") != nil
            guard play() else { return false }
            ok = ok && measurePlaying(seconds: seconds, label: "playing")
            app?.hide(); Thread.sleep(forTimeInterval: 3)
            ok = ok && measurePlaying(seconds: seconds, label: "playing-hidden")
            app?.unhide(); app?.activate(); Thread.sleep(forTimeInterval: 3)
            send("tabAnalysis"); Thread.sleep(forTimeInterval: 3)
            ok = ok && measurePlaying(seconds: seconds, label: "playing-analysis")
            send("tabOutput"); Thread.sleep(forTimeInterval: 1)
            // ⌘L karaoke: costs while shown, nothing once closed again.
            send("karaoke"); Thread.sleep(forTimeInterval: 3)
            ok = ok && measurePlaying(seconds: seconds, label: "karaoke-open")
            send("karaoke"); Thread.sleep(forTimeInterval: 3)
            ok = ok && measurePlaying(seconds: seconds, label: "karaoke-closed")
            send("playPause"); settle(paused: true)
            ok = ok && measure(seconds: seconds, label: "paused-after-play") != nil

            quit()
            _ = shell("/usr/bin/defaults", "write", bundleID, "syncEnabled", "-bool", "true")
            guard launch(appURL) else { return false }
            Thread.sleep(forTimeInterval: 45)
            send("tabOutput"); Thread.sleep(forTimeInterval: 1)
            ok = ok && measure(seconds: seconds, label: "paused-sync") != nil
            guard play() else { return false }
            ok = ok && measurePlaying(seconds: seconds, label: "playing-sync")
            send("playPause")
            return ok
        }
        if ok { print("Saved to \(csv.path)") }
        return ok
    }

    /// Starts playback and checks that the output device is actually running.
    static func play() -> Bool {
        send("playPause")
        settle(paused: false)
        guard outputRunning() else {
            fputs("Playback did not start: the installed Kveikur needs KVEIKUR_COMMANDS support and a queue to resume.\n", stderr)
            return false
        }
        return true
    }

    static func outputRunning() -> Bool {
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return false }
        var running = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    static func send(_ command: String) {
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("dev.kveikur.command"), object: command,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    static func launch(_ url: URL) -> Bool {
        guard shell("/usr/bin/open", "-a", url.path, "--env", "KVEIKUR_COMMANDS=1") else { return false }
        for _ in 0..<50 where app == nil { Thread.sleep(forTimeInterval: 0.2) }
        return app != nil
    }

    static func quit() {
        guard let running = app else { return }
        let pid = running.processIdentifier
        running.terminate()
        // isTerminated needs a run loop; a signal-0 probe does not.
        for _ in 0..<100 where kill(pid, 0) == 0 { Thread.sleep(forTimeInterval: 0.1) }
        if kill(pid, 0) == 0 { running.forceTerminate(); Thread.sleep(forTimeInterval: 0.5) }
    }

    @discardableResult
    static func shell(_ path: String, _ arguments: String...) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = arguments
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
