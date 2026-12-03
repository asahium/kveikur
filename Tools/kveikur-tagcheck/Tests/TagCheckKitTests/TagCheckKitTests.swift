import CryptoKit
import KveikurCore
import XCTest
@testable import TagCheckKit

func track(_ folder: String, _ file: String, title: String? = "T", artist: String? = "A", album: String? = "Album",
           albumArtist: String? = nil, no: Int? = nil, disc: Int? = nil, rate: Double = 44100, bits: Int = 16,
           codec: String = "FLAC", lossless: Bool = true) -> TrackMetadata {
    var t = TrackMetadata(path: "\(folder)/\(file)", mtime: 100, size: 1000)
    t.title = title
    t.artist = artist
    t.album = album
    t.albumArtist = albumArtist
    t.trackNumber = no
    t.discNumber = disc
    t.duration = 200
    t.format = SourceFormat(codec: codec, sampleRate: rate, bitDepth: bits, channels: 2, lossless: lossless)
    return t
}

/// A clean album of `n` numbered tracks.
func album(_ folder: String, _ n: Int = 4) -> [TrackMetadata] {
    (1...n).map { track(folder, "\($0).flac", title: "T\($0)", albumArtist: "AA", no: $0) }
}

final class LintTests: XCTestCase {
    func rules(_ tracks: [TrackMetadata], rg: [String: RGFlags]? = nil) -> Set<String> {
        Set(Lint.issues(in: tracks, replayGain: rg).map(\.rule))
    }

    func testCleanAlbumHasNoFindings() {
        XCTAssertEqual(Lint.issues(in: album("/m/a")), [])
    }

    func testMoreThanOneAlbumNameOrAlbumArtist() {
        var t = album("/m/a")
        t[3].album = "Other"
        t[2].albumArtist = "BB"
        let issues = Lint.issues(in: t)
        XCTAssertEqual(issues.first { $0.rule == Rule.albumNames }?.message, "2 album names: \"Album\" (3), \"Other\" (1)")
        XCTAssertEqual(issues.first { $0.rule == Rule.albumArtists }?.message, "2 album artists: \"AA\" (3), \"BB\" (1)")
        // Tracks with no album artist at all are not a conflict.
        var u = album("/m/a")
        u[0].albumArtist = nil
        XCTAssertFalse(rules(u).contains(Rule.albumArtists))
    }

    func testTrackNumbers() {
        var t = album("/m/a", 6)
        t[1].trackNumber = nil            // missing
        t[3].trackNumber = 3              // duplicate of t[2]
        t[5].trackNumber = 9              // 2, 4, 6-8 absent: gap
        let issues = Lint.issues(in: t)
        XCTAssertEqual(issues.first { $0.rule == Rule.trackNumberMissing }?.items, ["2.flac"])
        let dup = issues.first { $0.rule == Rule.trackNumberDuplicate }
        XCTAssertEqual(dup?.message, "track 3 on 2 files")
        XCTAssertEqual(dup?.items, ["3.flac", "4.flac"])
        XCTAssertEqual(issues.first { $0.rule == Rule.trackNumberGap }?.message, "no track 2, 4, 6-8 (numbers run to 9)")
    }

    func testTrackNumbersArePerDisc() {
        let d1 = (1...3).map { track("/m/a", "d1-\($0).flac", no: $0, disc: 1) }
        let d2 = (1...3).map { track("/m/a", "d2-\($0).flac", no: $0, disc: 2) }
        XCTAssertEqual(Lint.issues(in: d1 + d2), [])
        // A gap on disc 2 is named with its disc.
        let broken = d1 + d2.filter { $0.trackNumber != 2 }
        XCTAssertEqual(Lint.issues(in: broken).map(\.message), ["disc 2: no track 2 (numbers run to 3)"])
    }

    func testMissingArtistAndTitle() {
        var t = album("/m/a")
        t[0].artist = nil
        t[1].artist = "  "
        t[2].title = nil
        let issues = Lint.issues(in: t)
        XCTAssertEqual(issues.first { $0.rule == Rule.missingArtist }?.items, ["1.flac", "2.flac"])
        XCTAssertEqual(issues.first { $0.rule == Rule.missingTitle }?.items, ["3.flac"])
    }

    func testMixedSampleRatesAndBitDepths() {
        var t = album("/m/a")
        t[0].format = SourceFormat(codec: "FLAC", sampleRate: 96000, bitDepth: 24, channels: 2, lossless: true)
        let issues = Lint.issues(in: t)
        XCTAssertEqual(issues.first { $0.rule == Rule.sampleRates }?.message, "sample rates: \"44.1 kHz\" (3), \"96 kHz\" (1)")
        XCTAssertEqual(issues.first { $0.rule == Rule.bitDepths }?.message, "bit depths: \"16 bit\" (3), \"24 bit\" (1)")
        // A lossy track next to lossless ones has no bit depth and is not a mismatch.
        var u = album("/m/a")
        u[0].format = SourceFormat(codec: "MP3", sampleRate: 44100, bitDepth: 0, channels: 2, lossless: false)
        XCTAssertFalse(rules(u).contains(Rule.bitDepths))
    }

    func testPartialReplayGain() {
        let t = album("/m/a")
        func flags(_ t: TrackMetadata, track: Bool, album: Bool) -> RGFlags { RGFlags(mtime: 100, size: 1000, track: track, album: album) }
        var rg: [String: RGFlags] = [:]
        for (i, x) in t.enumerated() { rg[x.path] = flags(x, track: i != 3, album: false) }
        let issues = Lint.issues(in: t, replayGain: rg)
        XCTAssertEqual(issues.count, 1)
        XCTAssertEqual(issues[0].message, "track gain on 3 of 4 tracks")
        XCTAssertEqual(issues[0].items, ["4.flac"])
        // All or none is fine, and unread files skip the rule.
        for x in t { rg[x.path] = flags(x, track: true, album: false) }
        XCTAssertEqual(Lint.issues(in: t, replayGain: rg), [])
        rg[t[0].path] = nil
        XCTAssertEqual(Lint.issues(in: t, replayGain: rg), [])
        XCTAssertFalse(rules(t, rg: nil).contains(Rule.replayGain))
    }

    func testAnalyzeGroupsByFolderAndCounts() {
        var bad = album("/m/bad")
        bad[0].artist = nil
        bad[1].album = "X"
        let r = Lint.analyze(album("/m/ok") + bad, diskNames: ["/m/ok": ["e\u{301}.flac"]])
        XCTAssertEqual(r.foldersChecked, 2)
        XCTAssertEqual(r.tracksChecked, 8)
        XCTAssertEqual(r.folders.map(\.folder), ["/m/bad", "/m/ok"])
        XCTAssertEqual(r.ruleCounts[Rule.missingArtist], 1)
        XCTAssertEqual(r.ruleCounts[Rule.nameNotNFC], 1)
        let text = Render.text(r)
        XCTAssertTrue(text.contains("/m/bad  (4 tracks)"))
        XCTAssertTrue(text.contains("8 tracks in 2 folders checked; 2 folders with findings."))
        let data = Render.json(r).data(using: .utf8)!
        let back = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual((back?["folders"] as? [Any])?.count, 2)
        XCTAssertEqual(back?["tracksChecked"] as? Int, 8)
    }
}

final class IndexTests: XCTestCase {
    var dir: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("kveikur-tagcheck-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// A real `LibraryStore` file holding one folder per rule.
    func makeIndex() throws -> URL {
        let url = dir.appendingPathComponent("library.sqlite")
        var tracks = album("/m/clean")
        var multi = album("/m/multi")
        multi[1].album = "Other"
        multi[2].albumArtist = "BB"
        var numbers = album("/m/numbers", 5)
        numbers[1].trackNumber = nil
        numbers[3].trackNumber = 3
        var tags = album("/m/tags")
        tags[0].artist = nil
        tags[1].title = nil
        var fmt = album("/m/format")
        fmt[0].format = SourceFormat(codec: "FLAC", sampleRate: 96000, bitDepth: 24, channels: 2, lossless: true)
        tracks += multi + numbers + tags + fmt
        var store: LibraryStore? = try LibraryStore(url: url)
        store?.upsert(tracks)
        store = nil
        return url
    }

    func testReadsEveryRuleFromARealIndexWithoutChangingIt() throws {
        let url = try makeIndex()
        let before = Insecure.MD5.hash(data: try Data(contentsOf: url))
        let rows = try IndexReader.read(url)
        XCTAssertEqual(rows.count, 4 + 4 + 5 + 4 + 4)
        let r = Lint.analyze(IndexReader.filter(rows, roots: ["/m"]))
        XCTAssertEqual(r.foldersChecked, 5)
        XCTAssertEqual(r.folders.map(\.folder), ["/m/format", "/m/multi", "/m/numbers", "/m/tags"])
        XCTAssertEqual(r.ruleCounts, [
            Rule.albumNames: 1, Rule.albumArtists: 1, Rule.trackNumberMissing: 1, Rule.trackNumberDuplicate: 1, Rule.trackNumberGap: 2,
            Rule.missingArtist: 1, Rule.missingTitle: 1, Rule.sampleRates: 1, Rule.bitDepths: 1,
        ])
        // Columns survive the round trip.
        let t = rows.first { $0.path == "/m/format/1.flac" }
        XCTAssertEqual(t?.format?.sampleRate, 96000)
        XCTAssertEqual(t?.format?.bitDepth, 24)
        XCTAssertEqual(t?.trackNumber, 1)
        XCTAssertEqual(t?.albumArtist, "AA")
        XCTAssertEqual(Insecure.MD5.hash(data: try Data(contentsOf: url)), before, "index file untouched")
    }

    func testReadOnlyConnectionCannotCreateAnIndex() {
        XCTAssertThrowsError(try IndexReader.read(dir.appendingPathComponent("missing.sqlite")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("missing.sqlite").path))
    }

    func testFilterByRootOrFile() {
        let t = album("/m/a") + album("/m/ab") + album("/other/a")
        XCTAssertEqual(IndexReader.filter(t, roots: ["/m/a"]).count, 4)
        XCTAssertEqual(IndexReader.filter(t, roots: ["/m/a/2.flac"]).map(\.path), ["/m/a/2.flac"])
        XCTAssertEqual(IndexReader.filter(t, roots: ["/m"]).count, 8)
    }
}

final class DiskNameTests: XCTestCase {
    var dir: URL!
    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("kveikur-tagcheck-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testFindsDecomposedFileAndFolderNames() throws {
        let nfd = "Sigur Ro\u{301}s"          // NFD: o + combining acute
        let nfc = "Sigur R\u{F3}s"
        XCTAssertNotEqual(Array(nfd.utf8), Array(nfc.utf8))
        let album = dir.appendingPathComponent(nfd).appendingPathComponent("Album")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        let goodFile = album.appendingPathComponent("01 \(nfc).flac")
        let badFile = album.appendingPathComponent("02 Ro\u{301}.flac")
        // Foundation spells names in NFD on the way to the file system; raw bytes keep the NFC name.
        let fd = open(goodFile.path.pathKey, O_CREAT | O_WRONLY, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        close(fd)
        try Data([1]).write(to: badFile)
        try Data([1]).write(to: album.appendingPathComponent("Ro\u{301}.lyricsfile.yaml"))
        // The file system must keep the spelling for this test to mean anything.
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: album.path)
        try XCTSkipUnless(onDisk.contains { !$0.utf8.elementsEqual($0.pathKey.utf8) }, "file system normalizes names")

        // The index holds NFC keys.
        let folder = album.path.pathKey
        let found = DiskNames.scan(folders: [folder], roots: [dir.path])
        XCTAssertEqual(found[folder]?.count, 1)
        XCTAssertTrue(found[folder]?.first?.contains("02 R") ?? false)
        // The artist folder is the ancestor with the bad name, listed under the root.
        XCTAssertEqual(found[dir.path.pathKey]?.map { $0.pathKey }, [nfc + "/"])
        XCTAssertEqual(found.count, 2)
        // Sidecars only count with allFiles.
        XCTAssertEqual(DiskNames.scan(folders: [folder], roots: [dir.path], allFiles: true)[folder]?.count, 2)
    }

    func testCleanFolderHasNoFindings() throws {
        try Data([1]).write(to: dir.appendingPathComponent("a.flac"))
        XCTAssertTrue(DiskNames.scan(folders: [dir.path.pathKey], roots: [dir.deletingLastPathComponent().path]).isEmpty)
    }
}

final class ReplayGainResumeTests: XCTestCase {
    func tracks(_ n: Int) -> [TrackMetadata] { album("/m/a", n) }

    func testReadsOnlyNewOrChangedAndStopsOnRequest() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var t = tracks(5)
        var cache = RGCache()
        var read: [String] = []
        let tags: [String: String] = ["REPLAYGAIN_TRACK_GAIN": "-6.5 dB"]
        // Ctrl-C after two files.
        let n = await ReplayGainScan.run(t, cache: &cache, saveTo: url, read: { read.append($0.fileName); return tags },
                                         wait: {}, stop: { read.count >= 2 })
        XCTAssertEqual(n, 2)
        var again = RGCache.load(url)
        XCTAssertEqual(again.files.count, 2)
        XCTAssertEqual(again.files[t[0].path]?.track, true)
        XCTAssertEqual(again.files[t[0].path]?.album, false)

        t[0].mtime = 999   // changed since
        XCTAssertEqual(again.current(for: t).count, 1)
        read = []
        let m = await ReplayGainScan.run(t, cache: &again, saveTo: url, read: { read.append($0.fileName); return [:] }, wait: {}, stop: { false })
        XCTAssertEqual(m, 4)
        XCTAssertEqual(read, ["1.flac", "3.flac", "4.flac", "5.flac"])
        XCTAssertEqual(again.current(for: t).count, 5)
    }

    func testWaitsBeforeEachRead() async {
        var cache = RGCache()
        var waits = 0
        await ReplayGainScan.run(tracks(3), cache: &cache, saveTo: nil, read: { _ in [:] }, wait: { waits += 1 }, stop: { false })
        XCTAssertEqual(waits, 3)
        // Cached files are skipped without waiting.
        waits = 0
        await ReplayGainScan.run(tracks(3), cache: &cache, saveTo: nil, read: { _ in [:] }, wait: { waits += 1 }, stop: { false })
        XCTAssertEqual(waits, 0)
    }

    func testFlagsAreCaseInsensitiveAndIgnoreEmpty() {
        let f = ReplayGainScan.flags(from: ["REPLAYGAIN_ALBUM_GAIN": "-3 dB", "replaygain_track_gain": " "], mtime: 1, size: 2)
        XCTAssertEqual(f, RGFlags(mtime: 1, size: 2, track: false, album: true))
    }
}
