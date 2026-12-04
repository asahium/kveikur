@testable import KveikurCore
import XCTest

final class LibraryQueryTests: XCTestCase {
    private func track(_ path: String, artist: String? = nil, albumArtist: String? = nil, album: String? = nil,
                       title: String? = nil, genre: String? = nil, year: String? = nil, disc: Int? = nil, no: Int? = nil,
                       codec: String = "FLAC", rate: Double = 44100, bits: Int = 16, lossless: Bool = true,
                       duration: Double = 200) -> TrackMetadata {
        var m = TrackMetadata(path: path, mtime: 0, size: 0)
        m.artist = artist
        m.albumArtist = albumArtist
        m.album = album
        m.title = title
        m.genre = genre
        m.year = year
        m.discNumber = disc
        m.trackNumber = no
        m.duration = duration
        m.format = SourceFormat(codec: codec, sampleRate: rate, bitDepth: bits, channels: 2, lossless: lossless)
        return m
    }

    private lazy var library: LibraryQueryIndex = {
        LibraryQueryIndex([
            QueryTrack(track("/m/Metallica/1986 Master of Puppets/02.flac", artist: "Metallica", album: "Master of Puppets",
                             title: "Master of Puppets", genre: "Thrash Metal", year: "1986-03-03", disc: 1, no: 2), plays: 12, liked: true),
            QueryTrack(track("/m/Metallica/1986 Master of Puppets/01.flac", artist: "Metallica", album: "Master of Puppets",
                             title: "Battery", genre: "Thrash Metal", year: "1986", disc: 1, no: 1), plays: 3),
            QueryTrack(track("/m/Metallica/1983 Kill 'Em All/01.flac", artist: "Metallica", album: "Kill 'Em All",
                             title: "Hit the Lights", genre: "Thrash Metal", year: "1983", no: 1, rate: 96000, bits: 24)),
            QueryTrack(track("/m/Lulu/01.mp3", artist: "Lou Reed & Metallica", album: "Lulu", title: "Brandenburg Gate",
                             year: "2011", no: 1, codec: "MP3", bits: 0, lossless: false, duration: 600), rating: 3),
            QueryTrack(track("/m/Motörhead/Ace/01.flac", artist: "Motörhead", album: "Ace of Spades", title: "Ace of Spades",
                             genre: "Heavy Metal; Live", year: "1980", no: 1), plays: 1),
            QueryTrack(track("/m/Davis/Kind of Blue/01.m4a", artist: "Miles Davis", album: "Kind of Blue", title: "So What",
                             genre: "Jazz", year: "1959", no: 1, codec: "ALAC", duration: 545), rating: 9),
        ])
    }()

    private func titles(_ q: String, literal: Bool = true) -> [String] {
        let lib = library
        return lib.albumOrder(lib.matches(LibraryQuery(q), literalWords: literal)).map { lib.tracks[$0].metadata.title ?? "" }
    }

    func testTokensKeepQuotedPhrases() {
        XCTAssertEqual(LibraryQuery.tokens(#"a:"iron maiden"|megadeth  "y:1990" x"#).map(\.text),
                       ["a:iron maiden|megadeth", "y:1990", "x"])
        XCTAssertEqual(LibraryQuery.tokens(#""y:1990""#).first?.quoted, true)
        XCTAssertEqual(LibraryQuery.tokens(#"a:"x""#).first?.quoted, false)
    }

    func testParse() {
        let q = LibraryQuery(#"a:metallica y:1983-1991 -g:live is:lossless puppets -remaster sr:>48k len:<3:30"#)
        XCTAssertEqual(q.words, ["puppets"])
        XCTAssertEqual(q.excludedWords, ["remaster"])
        XCTAssertEqual(q.conditions.map(\.field), [.artist, .year, .genre, .flag, .rate, .length])
        XCTAssertEqual(q.conditions[1].test, .number(min: 1983, max: 1991, minOpen: false, maxOpen: false))
        XCTAssertTrue(q.conditions[2].negated)
        XCTAssertEqual(q.conditions[4].test, .number(min: 48000, max: nil, minOpen: true, maxOpen: false))
        XCTAssertEqual(q.conditions[5].test, .number(min: nil, max: 210, minOpen: false, maxOpen: true))
        XCTAssertTrue(q.problems.isEmpty)
        XCTAssertEqual(LibraryQuery("year>=2000").conditions.first?.test, .number(min: 2000, max: nil, minOpen: false, maxOpen: false))
        XCTAssertEqual(LibraryQuery("sr:44.1k").conditions.first?.test, .number(min: 44100, max: 44100, minOpen: false, maxOpen: false))
        XCTAssertEqual(LibraryQuery("len:10").conditions.first?.test, .number(min: 600, max: 600, minOpen: false, maxOpen: false))
    }

    func testProblemsAndPlainWords() {
        XCTAssertEqual(LibraryQuery("artst:metallica").problems, ["unknown filter artst:"])
        XCTAssertEqual(LibraryQuery("y:abc").problems, ["can't read y:abc"])
        XCTAssertEqual(LibraryQuery("a:").problems, ["a: needs a value"])
        XCTAssertEqual(LibraryQuery("is:loud").problems, ["can't read is:loud"])
        let q = LibraryQuery("re:zero <3 -")
        XCTAssertEqual(q.words, ["re:zero", "<3", "-"])
        XCTAssertFalse(q.hasFilters)
    }

    func testArtistMatchesAlbumArtistAndFeaturedCredits() {
        XCTAssertEqual(titles("a:metallica"), ["Brandenburg Gate", "Hit the Lights", "Battery", "Master of Puppets"])
        XCTAssertEqual(titles("a:=metallica"), ["Hit the Lights", "Battery", "Master of Puppets"])
        XCTAssertEqual(titles("a:METALLICA -a:lou"), ["Hit the Lights", "Battery", "Master of Puppets"])
        XCTAssertEqual(titles("a:davis|motorhead"), ["So What", "Ace of Spades"])
    }

    func testFoldsCaseAndDiacritics() {
        XCTAssertEqual(titles("a:motorhead"), ["Ace of Spades"])
        XCTAssertEqual(titles("MOTÖRHEAD"), ["Ace of Spades"])
    }

    func testNumbersFlagsAndHistory() {
        XCTAssertEqual(titles("y:<1984"), ["Hit the Lights", "So What", "Ace of Spades"])
        XCTAssertEqual(titles("y:1983-1986 a:metallica"), ["Hit the Lights", "Battery", "Master of Puppets"])
        XCTAssertEqual(titles("is:hires"), ["Hit the Lights"])
        XCTAssertEqual(titles("is:lossy"), ["Brandenburg Gate"])
        XCTAssertEqual(titles("f:m4a"), ["So What"])
        XCTAssertEqual(titles("f:flac -is:played"), ["Hit the Lights"])
        XCTAssertEqual(titles("plays:>=3"), ["Battery", "Master of Puppets"])
        XCTAssertEqual(titles("plays:0"), ["Brandenburg Gate", "Hit the Lights", "So What"])
        XCTAssertEqual(titles("is:liked"), ["Master of Puppets"])
        XCTAssertEqual(titles("r:>=8"), ["So What"])
        XCTAssertEqual(titles("len:>9.5"), ["Brandenburg Gate"])
        XCTAssertEqual(titles("len:9-9.5"), ["So What"])
        XCTAssertEqual(titles("bits:24"), ["Hit the Lights"])
        XCTAssertEqual(titles("-bits:16"), ["Brandenburg Gate", "Hit the Lights"])
    }

    func testFreeWordsLiteralOrLeftToFuzzy() {
        XCTAssertEqual(titles("g:metal puppets"), ["Battery", "Master of Puppets"])
        XCTAssertEqual(titles("g:metal -spades"), ["Hit the Lights", "Battery", "Master of Puppets"])
        XCTAssertEqual(titles("g:metal pupets", literal: true), [])
        XCTAssertEqual(titles("g:metal pupets", literal: false).count, 4)
    }

    func testAlbumOrderKeepsAlbumsWholeAndChronological() {
        XCTAssertEqual(titles("a:=metallica"), ["Hit the Lights", "Battery", "Master of Puppets"])
        let lib = LibraryQueryIndex([QueryTrack(track("/a/untagged.flac")), QueryTrack(track("/z/x.flac", artist: "Zz", title: "Tagged"))])
        XCTAssertEqual(lib.albumOrder([0, 1]), [1, 0])
        // Year wins over the album name: Garage Inc. (1998) after Kill 'Em All (1983).
        let years = LibraryQueryIndex([
            QueryTrack(track("/m/g/01.flac", artist: "Metallica", album: "Garage Inc.", title: "Free Speech", year: "1998", no: 1)),
            QueryTrack(track("/m/k/01.flac", artist: "Metallica", album: "Kill 'Em All", title: "Hit the Lights", year: "1983", no: 1)),
        ])
        XCTAssertEqual(years.albumOrder([0, 1]), [1, 0])
    }

    func testCommands() {
        XCTAssertNil(LibraryCommand.parse("add"))
        // The palette, not the parser, decides when a command title wins over a verb.
        XCTAssertEqual(LibraryCommand.parse("Add to queue")?.query.words, ["to", "queue"])
        XCTAssertEqual(LibraryCommand.parse(":add a:metallica")?.verb, .add)
        XCTAssertEqual(LibraryCommand.parse("add  a:metallica")?.query.conditions.count, 1)
        XCTAssertEqual(LibraryCommand.parse("next g:jazz")?.verb, .next)
        XCTAssertEqual(LibraryCommand.parse("PLAY y:<1970")?.verb, .play)
        XCTAssertTrue(LibraryCommand.parse("add ")?.query.isEmpty == true)

        let pl = LibraryCommand.parse("pl Thrash a:metallica y:<1990")
        XCTAssertEqual(pl?.verb, .playlist)
        XCTAssertEqual(pl?.playlist, "Thrash")
        XCTAssertEqual(pl?.query.conditions.map(\.field), [.artist, .year])

        let quoted = LibraryCommand.parse(#"playlist "Road trip" a:"iron maiden""#)
        XCTAssertEqual(quoted?.playlist, "Road trip")
        XCTAssertEqual(quoted?.query.conditions.first?.test, .contains(["iron maiden"]))

        XCTAssertNil(LibraryCommand.parse("pl ")?.playlist)
    }

    func testPlayCountsFromStore() throws {
        let store = try LibraryStore(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite"))
        let m = track("/m/x.flac", artist: "A", title: "T")
        store.upsert([m])
        store.recordPlay(m, at: Date())
        store.recordPlay(m, at: Date())
        XCTAssertEqual(store.playCounts(), ["/m/x.flac": 2])
    }
}
