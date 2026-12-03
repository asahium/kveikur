import KveikurCore
import XCTest
@testable import BackupKit

final class BackupTests: XCTestCase {
    var root: URL!
    let fm = FileManager.default
    let t0 = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("kveikur-backup-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? fm.removeItem(at: root) }

    func locations(_ name: String) -> Locations {
        let base = root.appendingPathComponent(name)
        return Locations(stateFolder: base.appendingPathComponent("state"), database: base.appendingPathComponent("library.sqlite"),
                         playlistsFolder: base.appendingPathComponent("playlists"), deviceID: "DEV-\(name)")
    }

    func meta(_ artist: String?, _ title: String, album: String? = "Album", duration: Double = 200) -> TrackMetadata {
        var m = TrackMetadata(path: "/music/\(title).flac", mtime: 0, size: 0)
        m.artist = artist
        m.title = title
        m.album = album
        m.duration = duration
        return m
    }

    /// Likes, a rating, a playlist, tagged plays (event + play), untagged plays and a Last.fm style play.
    @discardableResult
    func buildSource(_ loc: Locations) throws -> (state: UserState, plays: [PlayRow], events: [EventRow]) {
        let store = UserStateStore(folder: loc.stateFolder, deviceID: loc.deviceID)
        store.refresh()
        try store.setLiked(true, trackID: "a||one", updatedAt: t0)
        try store.setLiked(true, trackID: "a||two", updatedAt: t0.addingTimeInterval(5))
        try store.setLiked(false, trackID: "a||two", updatedAt: t0.addingTimeInterval(9))
        try store.setAlbumRating(9, albumID: "a|album", updatedAt: t0)
        try store.setPlaylist(SharedPlaylist(id: "mix", name: "Mix", trackIDs: ["a||one", "a||two"], updatedAt: t0))

        try fm.createDirectory(at: loc.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        let library = try LibraryStore(url: loc.database)
        for (n, title) in ["One", "Two", "Three"].enumerated() {
            let m = meta("Artist, The \"Band\"", title)
            let event = PlaybackEvent(trackID: TrackIdentity.trackID(m)!, startedAt: t0.addingTimeInterval(Double(n) * 600),
                                      listenedDuration: 120, deviceID: loc.deviceID)
            XCTAssertTrue(library.recordPlay(m, event: event))
            try store.append(event)
        }
        // Untagged: only in `plays`.
        var untagged = TrackMetadata(path: "/music/mystery.flac", mtime: 0, size: 0)
        untagged.duration = 61
        library.recordPlay(untagged, at: t0.addingTimeInterval(7_000))
        library.recordPlay(untagged, at: t0.addingTimeInterval(8_000))
        library.recordPlay(meta("Line\nBreak", "Multi\nLine"), at: t0.addingTimeInterval(9_000))

        try fm.createDirectory(at: loc.playlistsFolder, withIntermediateDirectories: true)
        try "#EXTM3U\n#EXTINF:200,Artist - One\n/music/One.flac\n".write(to: loc.playlistsFolder.appendingPathComponent("Mix.m3u8"), atomically: true, encoding: .utf8)
        try "#EXTM3U\n".write(to: loc.playlistsFolder.appendingPathComponent("Empty.m3u8"), atomically: true, encoding: .utf8)
        try "not a playlist".write(to: loc.playlistsFolder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)

        let read = try XCTUnwrap(ReadOnlyDB(url: loc.database))
        return (store.snapshot(), try read.plays(), try read.playEvents())
    }

    func export(_ loc: Locations, to name: String = "out") throws -> (URL, ExportResult) {
        let r = try Exporter.run(loc, to: root.appendingPathComponent(name), now: t0)
        return (r.folder, r)
    }

    // MARK: Tests

    func testExportWritesAllFilesAndCounts() throws {
        let src = locations("src")
        let truth = try buildSource(src)
        let (folder, r) = try export(src)

        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        let expected = "kveikur-backup-" + day.string(from: t0)
        XCTAssertEqual(folder.lastPathComponent, expected)
        for name in ["backup.json", "plays.csv", "listenbrainz.json", "state/likes.json", "state/ratings.json", "state/playlists.json", "playlists/Mix.m3u8", "playlists/Empty.m3u8"] {
            XCTAssertTrue(fm.fileExists(atPath: folder.appendingPathComponent(name).path), name)
        }
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("playlists/notes.txt").path))
        XCTAssertEqual(r.likes, 1)
        XCTAssertEqual(r.ratings, 1)
        XCTAssertEqual(r.playlists, 1)
        XCTAssertEqual(r.stateEvents, 3)
        XCTAssertEqual(r.plays, 6)
        XCTAssertEqual(r.playEvents, 3)
        XCTAssertEqual(r.playlistFiles, 2)
        XCTAssertEqual(truth.plays.count, 6)

        let bundle = try Importer.read(folder)
        XCTAssertEqual(bundle.plays, truth.plays)
        XCTAssertEqual(bundle.playEvents, truth.events)
        XCTAssertEqual(bundle.state.userState, truth.state)

        // A second export the same day does not overwrite the first.
        let (second, _) = try export(src)
        XCTAssertEqual(second.lastPathComponent, expected + "-2")
    }

    func testExportLeavesSourceUntouched() throws {
        let src = locations("src")
        try buildSource(src)
        func files() throws -> [String: Data] {
            var out: [String: Data] = [:]
            for case let url as URL in fm.enumerator(at: root.appendingPathComponent("src"), includingPropertiesForKeys: nil)! where !url.hasDirectoryPath {
                guard !url.lastPathComponent.hasSuffix("-shm") else { continue }
                out[url.path] = try Data(contentsOf: url)
            }
            return out
        }
        let before = try files()
        _ = try export(src)
        XCTAssertEqual(try files(), before)
    }

    func testRoundTripIntoFreshStateAndDatabase() throws {
        let src = locations("src"), dst = locations("dst")
        let truth = try buildSource(src)
        let (folder, _) = try export(src)
        let bundle = try Importer.read(folder)

        let plan = try Importer.plan(bundle, bundleFolder: folder, into: dst)
        XCTAssertEqual(plan, ImportPlan(likes: 2, ratings: 1, playlists: 1, stateEvents: 3, plays: 6, playEvents: 3, playlistFiles: 2))
        XCTAssertFalse(fm.fileExists(atPath: dst.database.path), "planning creates nothing")
        XCTAssertFalse(fm.fileExists(atPath: dst.stateFolder.path))

        let done = try Importer.apply(bundle, bundleFolder: folder, into: dst, isRunning: { false })
        XCTAssertEqual(done, plan)

        // State, through a store that loads the files from disk.
        let store = UserStateStore(folder: dst.stateFolder, deviceID: "x")
        store.refresh()
        XCTAssertEqual(store.snapshot(), truth.state)
        XCTAssertEqual(store.snapshot().likes.likedIDs, ["a||one"])
        XCTAssertEqual(store.snapshot().albumRating(for: "a|album"), 9)

        // Database: the same plays, untagged ones included, and the same events.
        let read = try XCTUnwrap(ReadOnlyDB(url: dst.database))
        XCTAssertEqual(try read.plays(), truth.plays)
        XCTAssertEqual(try read.playEvents(), truth.events)
        XCTAssertEqual(try read.plays().filter { $0.artist == nil }.count, 2)

        // Playlist files.
        XCTAssertEqual(try String(contentsOf: dst.playlistsFolder.appendingPathComponent("Mix.m3u8"), encoding: .utf8),
                       try String(contentsOf: src.playlistsFolder.appendingPathComponent("Mix.m3u8"), encoding: .utf8))
        XCTAssertTrue(fm.fileExists(atPath: dst.playlistsFolder.appendingPathComponent("Empty.m3u8").path))
    }

    func testImportingTwiceAddsNothing() throws {
        let src = locations("src"), dst = locations("dst")
        try buildSource(src)
        let (folder, _) = try export(src)
        let bundle = try Importer.read(folder)
        try Importer.apply(bundle, bundleFolder: folder, into: dst, isRunning: { false })

        func snapshot() throws -> [String: Data] {
            var out: [String: Data] = [:]
            for case let url as URL in fm.enumerator(at: root.appendingPathComponent("dst"), includingPropertiesForKeys: nil)! where !url.hasDirectoryPath {
                guard !url.lastPathComponent.hasSuffix("-shm"), !url.lastPathComponent.hasSuffix("-wal"), !url.lastPathComponent.hasSuffix(".sqlite") else { continue }
                out[url.path] = try Data(contentsOf: url)
            }
            return out
        }
        let before = try snapshot()
        let playsBefore = try XCTUnwrap(ReadOnlyDB(url: dst.database)).plays()
        let eventsBefore = try XCTUnwrap(ReadOnlyDB(url: dst.database)).playEvents()

        let again = try Importer.plan(bundle, bundleFolder: folder, into: dst)
        XCTAssertTrue(again.isEmpty, "\(again)")
        XCTAssertEqual(again.playlistFilesKept, 2)
        let applied = try Importer.apply(bundle, bundleFolder: folder, into: dst, isRunning: { false })
        XCTAssertTrue(applied.isEmpty)
        XCTAssertEqual(try snapshot(), before)
        XCTAssertEqual(try XCTUnwrap(ReadOnlyDB(url: dst.database)).plays(), playsBefore)
        XCTAssertEqual(try XCTUnwrap(ReadOnlyDB(url: dst.database)).playEvents(), eventsBefore)
    }

    func testImportMergesAndNeverDeletes() throws {
        let src = locations("src"), dst = locations("dst")
        try buildSource(src)
        let (folder, _) = try export(src)

        // The target already has its own things, one of them in conflict with the bundle.
        let mine = UserStateStore(folder: dst.stateFolder, deviceID: "mine")
        mine.refresh()
        try mine.setLiked(true, trackID: "mine||song", updatedAt: t0)
        try mine.setAlbumRating(4, albumID: "a|album", updatedAt: t0.addingTimeInterval(1_000))   // newer than the bundle's 9
        let ownEvent = PlaybackEvent(trackID: "mine||song", startedAt: t0.addingTimeInterval(-50), listenedDuration: 30, deviceID: "mine")
        try mine.append(ownEvent)
        try fm.createDirectory(at: dst.database.deletingLastPathComponent(), withIntermediateDirectories: true)
        var library: LibraryStore? = try LibraryStore(url: dst.database)
        library?.recordPlay(meta("Mine", "Song"), event: ownEvent)
        library = nil
        try fm.createDirectory(at: dst.playlistsFolder, withIntermediateDirectories: true)
        try "#EXTM3U\n# mine\n".write(to: dst.playlistsFolder.appendingPathComponent("Mix.m3u8"), atomically: true, encoding: .utf8)

        let bundle = try Importer.read(folder)
        let done = try Importer.apply(bundle, bundleFolder: folder, into: dst, isRunning: { false })
        XCTAssertEqual(done.ratings, 0, "the newer local rating wins")
        XCTAssertEqual(done.playlistFiles, 1)
        XCTAssertEqual(done.playlistFilesKept, 1)

        let store = UserStateStore(folder: dst.stateFolder, deviceID: "x")
        store.refresh()
        let s = store.snapshot()
        XCTAssertEqual(s.likes.likedIDs, ["a||one", "mine||song"])
        XCTAssertEqual(s.albumRating(for: "a|album"), 4)
        XCTAssertEqual(s.history.count, 4)
        XCTAssertTrue(s.history.contains(ownEvent))
        XCTAssertEqual(try XCTUnwrap(ReadOnlyDB(url: dst.database)).plays().count, 7)
        XCTAssertEqual(try XCTUnwrap(ReadOnlyDB(url: dst.database)).playEvents().count, 4)
        XCTAssertEqual(try String(contentsOf: dst.playlistsFolder.appendingPathComponent("Mix.m3u8"), encoding: .utf8), "#EXTM3U\n# mine\n")
    }

    func testRefusesWhileKveikurRuns() throws {
        let src = locations("src"), dst = locations("dst")
        try buildSource(src)
        let (folder, _) = try export(src)
        let bundle = try Importer.read(folder)
        XCTAssertThrowsError(try Importer.apply(bundle, bundleFolder: folder, into: dst, isRunning: { true })) {
            guard case BackupError.kveikurRunning = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertFalse(fm.fileExists(atPath: dst.stateFolder.path))
        XCTAssertFalse(fm.fileExists(atPath: dst.database.path))
        XCTAssertFalse(fm.fileExists(atPath: dst.playlistsFolder.path))
    }

    func testDryRunChangesNothing() throws {
        let src = locations("src"), dst = locations("dst")
        try buildSource(src)
        let (folder, _) = try export(src)
        let bundle = try Importer.read(folder)
        try fm.createDirectory(at: dst.stateFolder, withIntermediateDirectories: true)
        let before = try fm.contentsOfDirectory(atPath: root.appendingPathComponent("dst").path).sorted()
        let plan = try Importer.plan(bundle, bundleFolder: folder, into: dst)
        XCTAssertFalse(plan.isEmpty)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("dst").path).sorted(), before)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dst.stateFolder.path), [])
    }

    func testRejectsForeignFolders() throws {
        XCTAssertThrowsError(try Importer.read(root))
        try Data("{\"format\":\"other\",\"version\":1}".utf8).write(to: root.appendingPathComponent("backup.json"))
        XCTAssertThrowsError(try Importer.read(root))
    }

    func testCSVIsWellFormed() throws {
        let src = locations("src")
        let truth = try buildSource(src)
        let (folder, _) = try export(src)
        let text = try String(contentsOf: folder.appendingPathComponent("plays.csv"), encoding: .utf8)
        let rows = Self.parseCSV(text)
        XCTAssertEqual(rows.first, ["played_at", "played_at_unix", "artist", "title", "album", "duration_seconds", "path"])
        XCTAssertEqual(rows.count, truth.plays.count + 1)
        XCTAssertTrue(rows.allSatisfy { $0.count == 7 })
        let sorted = truth.plays.sorted { $0.at < $1.at }
        for (row, play) in zip(rows.dropFirst(), sorted) {
            XCTAssertEqual(row[1], String(Int64(play.at)))
            XCTAssertEqual(row[2], play.artist ?? "")
            XCTAssertEqual(row[3], play.title ?? "")
            XCTAssertEqual(row[4], play.album ?? "")
            XCTAssertEqual(Double(row[5]) ?? -1, play.duration ?? 0, accuracy: 0.001)
            XCTAssertEqual(row[6], play.path)
        }
        XCTAssertEqual(rows[1][2], "Artist, The \"Band\"", "commas and quotes survive")
        XCTAssertTrue(rows.contains { $0[3] == "Multi\nLine" }, "line breaks survive")
        XCTAssertEqual(rows[1][0], "2026-09-21T14:13:20Z")
    }

    func testListenBrainzFileIsWellFormed() throws {
        let src = locations("src")
        let truth = try buildSource(src)
        let (folder, r) = try export(src)
        let data = try Data(contentsOf: folder.appendingPathComponent("listenbrainz.json"))
        let listens = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertEqual(r.listenBrainzSkipped, 2, "the two untagged plays have no artist")
        XCTAssertEqual(listens.count, truth.plays.count - 2)
        XCTAssertEqual(r.listenBrainzListens, listens.count)
        var last = 0
        for l in listens {
            XCTAssertEqual(Set(l.keys), ["listened_at", "track_metadata"])
            let at = try XCTUnwrap(l["listened_at"] as? Int)
            XCTAssertGreaterThanOrEqual(at, last)
            last = at
            let m = try XCTUnwrap(l["track_metadata"] as? [String: Any])
            XCTAssertFalse((m["artist_name"] as? String ?? "").isEmpty)
            XCTAssertFalse((m["track_name"] as? String ?? "").isEmpty)
            let info = try XCTUnwrap(m["additional_info"] as? [String: Any])
            XCTAssertEqual(info["media_player"] as? String, "Kveikur")
        }
        let first = try XCTUnwrap(listens.first?["track_metadata"] as? [String: Any])
        XCTAssertEqual(first["artist_name"] as? String, "Artist, The \"Band\"")
        XCTAssertEqual(first["release_name"] as? String, "Album")
        XCTAssertEqual(listens.first?["listened_at"] as? Int, Int(t0.timeIntervalSince1970))
    }

    func testExportOfEmptyInstallation() throws {
        let r = try Exporter.run(locations("none"), to: root.appendingPathComponent("out"), now: t0)
        XCTAssertEqual(r.plays, 0)
        XCTAssertEqual(r.warnings.count, 3)
        let bundle = try Importer.read(r.folder)
        XCTAssertEqual(bundle.plays, [])
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("none").path), "nothing is created on the source side")
    }

    /// Minimal RFC 4180 reader for the test.
    static func parseCSV(_ text: String) -> [[String]] {
        var rows: [[String]] = [], row: [String] = [], field = ""
        var quoted = false
        var chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < chars.count, chars[i + 1] == "\"" { field.append("\""); i += 1 } else { quoted = false }
                } else { field.append(c) }
            } else if c == "\"" { quoted = true }
            else if c == "," { row.append(field); field = "" }
            else if c == "\r\n" || c == "\n" { row.append(field); rows.append(row); row = []; field = "" }
            else { field.append(c) }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty { row.append(field); rows.append(row) }
        chars.removeAll()
        return rows
    }
}
