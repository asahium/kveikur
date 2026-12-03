import Foundation
import KveikurCore
import SyncDoctor

let usage = """
usage: kveikur-sync-doctor [--folder <sync folder>] [--local <state folder>]

Read-only diagnosis of Kveikur's device sync. The sync folder comes from the app's preferences
(syncPath, else iCloud Drive/Kveikur); the local state folder defaults to
~/Library/Application Support/Kveikur/state.

reports   whether sync is enabled; devices (names, last offer, generation, playing state, queue length);
          claims; stale offers (older than 24 h) and offers dated in the future (clock skew);
          iCloud placeholders not downloaded yet; conflict copies (`likes 2.json`);
          files that do not decode; likes, ratings, playlists and history events per device and year;
          differences between the local copy and the shared folder
exit      0 when clean, 1 when a conflict copy or an undecodable file is found, 2 on a usage error
          Nothing is ever modified.

options   --folder <path>   inspect this sync folder instead of the one in the preferences
          --local <path>    inspect this local state folder
          -h, --help        this text
"""

var args = Array(CommandLine.arguments.dropFirst())
if args.contains("-h") || args.contains("--help") { print(usage); exit(0) }

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count else { FileHandle.standardError.write(Data("\(name) needs a value\n".utf8)); exit(2) }
    return args[i + 1]
}

let known: Set<String> = ["--folder", "--local"]
var skip = false
for a in args {
    if skip { skip = false; continue }
    if known.contains(a) { skip = true; continue }
    FileHandle.standardError.write(Data("unknown argument \(a)\n\n\(usage)\n".utf8))
    exit(2)
}

let settings = SyncSettings.read()
let folder: URL?
let source: String
if let path = option("--folder") {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
        FileHandle.standardError.write(Data("\(path) is not a folder\n".utf8))
        exit(2)
    }
    folder = URL(fileURLWithPath: path, isDirectory: true)
    source = "--folder"
} else {
    folder = settings.folder
    source = settings.source
}
let local = option("--local").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? UserStateStore.defaultFolder()

var report = Doctor.diagnose(syncFolder: folder, localState: local)
report.syncEnabled = settings.enabled
report.folderSource = source
print(report.text())
exit(report.problemCount == 0 ? 0 : 1)
