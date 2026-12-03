import BackupKit
import Foundation

let usage = """
usage: kveikur-backup export <dir> [options]
       kveikur-backup import <backup folder> [--dry-run] [options]

export   writes <dir>/kveikur-backup-YYYY-MM-DD/ (a numeric suffix if it exists) with
           backup.json         native bundle: likes, ratings, playlists, history events, every play
           plays.csv           every play, one row each
           listenbrainz.json   listens for ListenBrainz (plays without artist or title are left out)
           state/ playlists/   the state files and .m3u8 playlists as they are on disk
         The app's files are only read; library.sqlite through a read-only connection.
import   merges a native bundle into the app's local state: likes, ratings and playlists by the app's own
         merge rules, plays and events only when not already there, playlist files only when the name is free.
         Nothing is deleted or overwritten. Refuses while Kveikur is running.
         --dry-run   show what would be added and change nothing

options  --state <dir>       state folder          (default ~/Library/Application Support/Kveikur/state)
         --db <file>         library.sqlite        (default ~/Library/Application Support/Kveikur/library.sqlite)
         --playlists <dir>   playlists folder      (default: playlistsFolder in the preferences, else ~/Music/Kveikur Playlists)
         -h, --help          this text
"""

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

var args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty || args.contains("-h") || args.contains("--help") {
    print(usage)
    exit(args.isEmpty ? 2 : 0)
}

var locations = Locations.app()
var positional: [String] = []
var dryRun = false
var i = 1
while i < args.count {
    let a = args[i]
    func value() -> String {
        guard i + 1 < args.count else { fail("\(a) needs a value") }
        i += 1
        return args[i]
    }
    switch a {
    case "--state": locations.stateFolder = URL(fileURLWithPath: value(), isDirectory: true)
    case "--db": locations.database = URL(fileURLWithPath: value())
    case "--playlists": locations.playlistsFolder = URL(fileURLWithPath: value(), isDirectory: true)
    case "--dry-run": dryRun = true
    default:
        if a.hasPrefix("-") { fail("unknown option \(a)\n\n\(usage)") }
        positional.append(a)
    }
    i += 1
}
guard positional.count == 1 else { fail("expected one folder\n\n\(usage)") }
let folder = URL(fileURLWithPath: positional[0], isDirectory: true)

switch args[0] {
case "export":
    if dryRun { fail("--dry-run is for import") }
    do {
        let r = try Exporter.run(locations, to: folder)
        print("Wrote \(r.folder.path)")
        print("  likes \(r.likes), ratings \(r.ratings), playlists \(r.playlists), state history events \(r.stateEvents)")
        print("  plays \(r.plays), play events \(r.playEvents), playlist files \(r.playlistFiles)")
        print("  ListenBrainz listens \(r.listenBrainzListens), left out \(r.listenBrainzSkipped)")
        for w in r.warnings { print("  warning: \(w)") }
    } catch {
        fail("export failed: \(error)", code: 1)
    }
case "import":
    do {
        let bundle = try Importer.read(folder)
        func describe(_ p: ImportPlan) -> String {
            """
              likes \(p.likes), ratings \(p.ratings), playlists \(p.playlists), state history events \(p.stateEvents)
              plays \(p.plays), play events \(p.playEvents)
              playlist files \(p.playlistFiles) (\(p.playlistFilesKept) kept, name already in use)
            """ + (p.invalidEvents > 0 ? "\n  ignored invalid events: \(p.invalidEvents)" : "")
        }
        if dryRun {
            let plan = try Importer.plan(bundle, bundleFolder: folder, into: locations)
            print("Dry run, nothing changed. Would add:")
            print(describe(plan))
            if Locations.kveikurIsRunning() { print("  note: Kveikur is running; a real import is refused until it quits") }
        } else {
            let done = try Importer.apply(bundle, bundleFolder: folder, into: locations)
            print("Added:")
            print(describe(done))
        }
    } catch {
        fail("import failed: \(error)", code: 1)
    }
default:
    fail(usage)
}
