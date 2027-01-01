import AppKit
import Foundation
import KveikurCore

let usage = """
    kveikur-library: gets a music folder that was copied into iCloud Drive ready for Kveikur on every device.

    usage: kveikur-library [share|check|relink] [--from FOLDER]… [--to FOLDER]
      share    (default) index the new folder and put the index, lyrics, listening history, likes, ratings and playlists
               of this Mac into <new folder>/Kveikur, where the other devices look. Run it again at any time.
      check    compare the copy with the old folder and count what iCloud has uploaded. Changes nothing.
      relink   last step, with Kveikur closed: point this Mac's own history and playlists at the new folder (backed up first).

      --from   the old music folder (repeatable; default: Kveikur's library folders)
      --to     the copy (default: iCloud Drive/Music)

    Music files are only read. Nothing in the old folder is changed and nothing is ever deleted.
    """

func line(_ s: String) { print(s); fflush(stdout) }
func fail(_ s: String) -> Never { line(s); exit(1) }

let fm = FileManager.default
var mode = "share"
var from: [String] = []
var target = DeviceSync.defaultFolder?.deletingLastPathComponent().appendingPathComponent("Music").path
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    switch a {
    case "share", "check", "relink": mode = a
    case "--from": from.append(args.popFirst() ?? "")
    case "--to": target = args.popFirst()
    case "-h", "--help": print(usage); exit(0)
    default: print("unknown option \(a)\n\n\(usage)"); exit(2)
    }
}

func isFolder(_ u: URL) -> Bool {
    var dir: ObjCBool = false
    return fm.fileExists(atPath: u.path, isDirectory: &dir) && dir.boolValue
}

setpriority(PRIO_PROCESS, 0, 10)
let prefs = UserDefaults(suiteName: "dev.kveikur.player")
guard let target, isFolder(URL(fileURLWithPath: target)) else { fail("The new folder doesn't exist: \(target ?? "iCloud Drive is off")") }
let to = URL(fileURLWithPath: target, isDirectory: true).standardizedFileURL
let roots = (from.isEmpty ? prefs?.stringArray(forKey: "libraryRoots") ?? [] : from)
    .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }.filter { $0 != to }
guard !roots.isEmpty else { fail("Which folder was the music in? Add --from FOLDER.") }
for r in roots where !isFolder(r) { fail("Not a folder: \(r.path)") }
for r in roots where (r.path + "/").hasPrefix(to.path + "/") || (to.path + "/").hasPrefix(r.path + "/") {
    fail("The old and the new folder must not contain each other: \(r.path)")
}
/// The copy holds either the old folder itself or what was in it.
let moves = roots.map { r -> (old: String, new: String) in
    let inside = to.appendingPathComponent(r.lastPathComponent, isDirectory: true)
    return (r.path.pathKey, (isFolder(inside) ? inside : to).path.pathKey)
}
for m in moves { line("\(m.old)  →  \(m.new)") }

func moved(_ path: String) -> String? {
    let p = path.pathKey
    return moves.first { p.hasPrefix($0.old + "/") }.map { $0.new + p.dropFirst($0.old.count) }
}

let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Kveikur", isDirectory: true)
let database = support.appendingPathComponent("library.sqlite")
let playlistsFolder = prefs?.string(forKey: "playlistsFolder").map { URL(fileURLWithPath: $0) } ?? PlaylistStore.defaultFolder()

switch mode {
case "check": check()
case "relink": do { try relink() } catch { fail(error.localizedDescription) }
default:
    do { try await share() } catch { fail(error.localizedDescription) }
    check()
}

// MARK: share

@MainActor func share() async throws {
    let tmp = fm.temporaryDirectory.appendingPathComponent("kveikur-library-\(UUID())", isDirectory: true)
    let own = support.appendingPathComponent("tools/kveikur-library", isDirectory: true)
    for d in [tmp, own] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    defer { try? fm.removeItem(at: tmp) }

    // The app's ID when it has one, so that this Mac stays one device; the app's preferences are not written.
    let idFile = own.appendingPathComponent("device-id")
    let device = prefs?.string(forKey: "deviceID") ?? (try? String(contentsOf: idFile, encoding: .utf8)) ?? UUID().uuidString
    try device.write(to: idFile, atomically: true, encoding: .utf8)

    let sync = to.appendingPathComponent("Kveikur", isDirectory: true)
    let shared = SharedLibrary(deviceID: device)
    shared.setFolder(sync)
    let index = try LibraryStore(url: own.appendingPathComponent("index.sqlite"))

    var old: LibraryStore?, copy: DatabaseCopy?
    if fm.fileExists(atPath: database.path) {
        copy = try DatabaseCopy(of: database, in: tmp)
        old = try LibraryStore(url: copy!.url)
    }

    // Tags the app already read from the same file are taken over; the scanner reads the rest.
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
    var known: [TrackMetadata] = []
    for var t in old?.allTracks() ?? [] where !CueTrackRef.isCue(t.url) {
        guard let p = moved(t.path), index.track(path: p) == nil,
              let v = try? URL(fileURLWithPath: p).resourceValues(forKeys: keys), let date = v.contentModificationDate,
              Int64(v.fileSize ?? -1) == t.size, abs(date.timeIntervalSince1970 - t.mtime) < 2 else { continue }
        t.path = p
        t.mtime = date.timeIntervalSince1970
        known.append(t)
    }
    index.upsert(known)
    line("Index: \(known.count) tracks taken over from Kveikur, looking for the rest…")
    let scanner = LibraryScanner(store: index)
    scanner.onProgress = { if $0.running { line("  read \($0.processed) of \($0.total)") } }
    await withCheckedContinuation { c in
        scanner.onFinished = { c.resume() }
        scanner.scan(roots: [to])
    }
    let tracks = index.allTracks()
    guard !tracks.isEmpty else { throw ToolError("No music in \(to.path)") }
    guard shared.publish(index) else { throw ToolError("Can't write to \(sync.path)") }
    line("Index: \(tracks.count) tracks shared.")

    let lyrics = LyricsService(shared: shared)
    var texts = lyrics.publishCache(of: tracks.map(\.url), updating: true)
    for m in moves {
        let here = tracks.filter { $0.path.pathKey.hasPrefix(m.new + "/") }.map(\.url)
        texts += lyrics.publishCache(of: here, cachedAs: { URL(fileURLWithPath: m.old + $0.path.pathKey.dropFirst(m.new.count)) }, updating: true)
    }
    line("Lyrics: \(texts) new or updated.")

    // A copy again: the app may be using its own state folder.
    let state = tmp.appendingPathComponent("state", isDirectory: true)
    if fm.fileExists(atPath: support.appendingPathComponent("state").path) { try fm.copyItem(at: support.appendingPathComponent("state"), to: state) }
    let store = UserStateStore(folder: state, deviceID: device, sharedFolder: sync.appendingPathComponent("state", isDirectory: true))
    try store.setSharedFolder(sync.appendingPathComponent("state", isDirectory: true))
    store.refresh()
    var add = UserState()
    let plays = copy?.playsWithoutEvent() ?? []
    let before = store.snapshot().history.count
    add.appendAll(plays.compactMap { $0.event(device: device) })
    var skipped: [String] = []
    if let old, isFolder(playlistsFolder) {
        let lists = PlaylistStore(folder: playlistsFolder)
        for url in lists.playlists() where store.snapshot().playlists[PlaylistStore.stableID(for: url)] == nil {
            let date = (try? url.resourceValues(forKeys: keys))?.contentModificationDate ?? Date()
            let p = lists.shared(lists.revision(of: url, updatedAt: date)) { old.track(path: $0.path).flatMap(TrackIdentity.trackID) }
            if p.trackIDs.contains(where: { $0.hasPrefix("path:") }) { skipped.append(p.name) } else { add.setPlaylist(p) }
        }
    }
    try store.merge(add)
    let s = store.snapshot()
    line("History: \(s.history.count) plays shared, \(s.history.count - before) of them new."
        + (plays.count > add.history.count ? " \(plays.count - add.history.count) without artist, title or length stay on this Mac only." : ""))
    line("Likes: \(s.likes.likedIDs.count). Rated albums: \(s.ratings.count). Playlists: \(s.playlists.count).")
    if !skipped.isEmpty { line("Playlists with tracks that aren't in the library, not shared: \(skipped.joined(separator: ", "))") }
}

// MARK: check

func check() {
    let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .ubiquitousItemIsUploadedKey, .isUbiquitousItemKey]
    func files(_ root: URL, _ body: (URL, URLResourceValues) -> Void) {
        let walker = fm.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        while let u = walker?.nextObject() as? URL {
            if let v = try? u.resourceValues(forKeys: keys), v.isRegularFile == true { body(u, v) }
        }
    }
    var total = 0
    var bad: [String] = []
    for r in roots {
        files(r) { u, v in
            // Lyrics written next to the old files after the copy travel through the shared folder.
            guard !u.lastPathComponent.hasSuffix(".lyricsfile.yaml"), let p = moved(u.standardizedFileURL.path) else { return }
            total += 1
            let size = (try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber
            if size?.int64Value != Int64(v.fileSize ?? -1) { bad.append((size == nil ? "missing: " : "different size: ") + p) }
        }
    }
    line(bad.isEmpty ? "Copy: all \(total) files are there." : "Copy: \(bad.count) of \(total) files are missing or differ:")
    bad.prefix(10).forEach { line("  \($0)") }
    if bad.count > 10 { line("  …") }

    var cloud = 0, uploaded = 0, left: Int64 = 0
    files(to) { _, v in
        guard v.isUbiquitousItem == true else { return }
        cloud += 1
        if v.ubiquitousItemIsUploaded == true { uploaded += 1 } else { left += Int64(v.fileSize ?? 0) }
    }
    if cloud == 0 {
        line("iCloud: this folder is not in iCloud Drive.")
    } else {
        line("iCloud: \(uploaded) of \(cloud) files uploaded" + (uploaded < cloud ? ", \(ByteCountFormatter.string(fromByteCount: left, countStyle: .file)) to go." : ". Everything is there."))
    }
}

// MARK: relink

func relink() throws {
    guard NSRunningApplication.runningApplications(withBundleIdentifier: "dev.kveikur.player").isEmpty else { fail("Quit Kveikur first.") }
    guard fm.fileExists(atPath: database.path) else { fail("No Kveikur library on this Mac.") }
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let backup = support.appendingPathComponent("tools/kveikur-library/backup-\(stamp)", isDirectory: true)
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    try DatabaseCopy.copy(database, to: backup.appendingPathComponent("library.sqlite"))
    let hasPlaylists = isFolder(playlistsFolder)
    if hasPlaylists { try fm.copyItem(at: playlistsFolder, to: backup.appendingPathComponent("playlists")) }
    line("Backup: \(backup.path)")
    func existing(_ p: String) -> String? {
        guard let n = moved(p), CueTrackRef.exists(URL(fileURLWithPath: n)) else { return nil }
        return n
    }
    line("History: \(try relinkPlays(in: database, existing)) tracks now point at the new folder.")
    if hasPlaylists {
        let lists = PlaylistStore(folder: playlistsFolder)
        var pairs: [(URL, URL)] = []
        for e in lists.playlists().flatMap(lists.entries) {
            if let n = existing(e.url.path) { pairs.append((e.url, URL(fileURLWithPath: n))) }
        }
        line("Playlists: \(lists.followMoves(pairs).count) changed.")
    }
    line("Now open Kveikur, add \(to.path) and remove the old folder from the library.")
}
