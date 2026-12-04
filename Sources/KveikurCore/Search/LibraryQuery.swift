import Foundation

/// A library query: filters such as `a:metallica y:1983-1991 -g:live is:lossless`, plus free words.
public struct LibraryQuery: Sendable, Equatable {
    public enum Field: String, CaseIterable, Sendable {
        case artist, album, title, genre, composer, path, year, format, rate, bits, length, plays, rating, flag

        public var keys: [String] {
            switch self {
            case .artist: return ["a", "artist"]
            case .album: return ["al", "album"]
            case .title: return ["t", "title"]
            case .genre: return ["g", "genre"]
            case .composer: return ["comp", "composer"]
            case .path: return ["p", "path", "folder"]
            case .year: return ["y", "year"]
            case .format: return ["f", "format", "codec"]
            case .rate: return ["sr", "rate"]
            case .bits: return ["bits"]
            case .length: return ["len", "length"]
            case .plays: return ["plays"]
            case .rating: return ["r", "rating"]
            case .flag: return ["is"]
            }
        }

        public var summary: String {
            switch self {
            case .artist: return "Artist or album artist"
            case .album: return "Album"
            case .title: return "Title"
            case .genre: return "Genre"
            case .composer: return "Composer"
            case .path: return "Folder or file name"
            case .year: return "Year"
            case .format: return "Codec or file extension"
            case .rate: return "Sample rate"
            case .bits: return "Bit depth"
            case .length: return "Length in minutes"
            case .plays: return "Times played"
            case .rating: return "Album rating, 1–10"
            case .flag: return Flag.allCases.map(\.rawValue).joined(separator: " ")
            }
        }

        public var example: String {
            switch self {
            case .artist: return "a:metallica  a:\"iron maiden\"|megadeth  a:=metallica"
            case .album: return "al:\"master of\""
            case .title: return "t:intro"
            case .genre: return "g:jazz  -g:live"
            case .composer: return "comp:bach"
            case .path: return "p:bootlegs"
            case .year: return "y:1986  y:1983-1991  y:<1970"
            case .format: return "f:flac  f:mp3"
            case .rate: return "sr:>48k  sr:44.1k"
            case .bits: return "bits:24"
            case .length: return "len:>10  len:3-5"
            case .plays: return "plays:0  plays:>=10"
            case .rating: return "r:>=8"
            case .flag: return "is:liked  is:hires  -is:played"
            }
        }

        var isNumeric: Bool {
            switch self {
            case .year, .rate, .bits, .length, .plays, .rating: return true
            default: return false
            }
        }

        static let byKey: [String: Field] = Dictionary(uniqueKeysWithValues: allCases.flatMap { f in f.keys.map { ($0, f) } })
    }

    public enum Flag: String, CaseIterable, Sendable {
        case liked, lossless, lossy, hires, played, unplayed, rated
    }

    public enum Test: Sendable, Equatable {
        /// Any alternative is a substring (folded).
        case contains([String])
        /// Any alternative equals the whole value (folded).
        case equals([String])
        case number(min: Double?, max: Double?, minOpen: Bool, maxOpen: Bool)
        case flag(Flag)
    }

    public struct Condition: Sendable, Equatable {
        public var field: Field
        public var test: Test
        public var negated: Bool
    }

    public var conditions: [Condition] = []
    /// Free words as typed; the caller decides whether they match fuzzily or literally.
    public var words: [String] = []
    /// `-word`: rows containing it are dropped (folded).
    public var excludedWords: [String] = []
    public var problems: [String] = []

    public var hasFilters: Bool { !conditions.isEmpty || !excludedWords.isEmpty }
    public var isEmpty: Bool { conditions.isEmpty && words.isEmpty && excludedWords.isEmpty }
    public var text: String { words.joined(separator: " ") }

    public init(_ query: String) {
        for token in Self.tokens(query) { add(token) }
    }

    public static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    struct Token: Equatable {
        var text: String
        /// Opened with a quote: always a literal word, never a filter.
        var quoted: Bool
    }

    /// Whitespace-separated, double quotes group (`a:"iron maiden"`), quotes are dropped.
    static func tokens(_ s: String) -> [Token] {
        var out: [Token] = []
        var cur = ""
        var inQuote = false
        var quoted = false
        var started = false
        for ch in s {
            if ch == "\"" {
                if !started { quoted = true }
                started = true
                inQuote.toggle()
            } else if ch.isWhitespace, !inQuote {
                if started { out.append(Token(text: cur, quoted: quoted)) }
                cur = ""; quoted = false; started = false
            } else {
                cur.append(ch)
                started = true
            }
        }
        if started { out.append(Token(text: cur, quoted: quoted)) }
        return out
    }

    private mutating func add(_ token: Token) {
        guard !token.quoted else {
            if !token.text.isEmpty { words.append(token.text) }
            return
        }
        var body = Substring(token.text)
        var negated = false
        if body.count > 1, body.first == "-" {
            negated = true
            body = body.dropFirst()
        }
        guard let sep = body.firstIndex(where: { ":<>=".contains($0) }), sep != body.startIndex else {
            negated ? excludedWords.append(Self.fold(String(body))) : words.append(token.text)
            return
        }
        let key = body[..<sep].lowercased()
        guard let field = Field.byKey[key] else {
            if key.allSatisfy(\.isLetter) { problems.append("unknown filter \(key):") }
            words.append(token.text)
            return
        }
        let value = String(body[sep] == ":" ? body[body.index(after: sep)...] : body[sep...])
        guard !value.isEmpty else {
            problems.append("\(key): needs a value")
            return
        }
        guard let test = Self.test(field, value) else {
            problems.append("can't read \(key):\(value)")
            return
        }
        conditions.append(Condition(field: field, test: test, negated: negated))
    }

    private static func test(_ field: Field, _ value: String) -> Test? {
        if field == .flag { return Flag(rawValue: value.lowercased()).map(Test.flag) }
        if field.isNumeric { return numberTest(field, value) }
        if value.hasPrefix("=") {
            let alts = value.dropFirst().split(separator: "|").map { fold(String($0)) }
            return alts.isEmpty ? nil : .equals(alts)
        }
        let alts = value.split(separator: "|").map { fold(String($0)) }
        return alts.isEmpty ? nil : .contains(alts)
    }

    private static func numberTest(_ field: Field, _ value: String) -> Test? {
        for (op, minOpen, maxOpen, isMin) in [(">=", false, false, true), ("<=", false, false, false),
                                              (">", true, false, true), ("<", false, true, false)] where value.hasPrefix(op) {
            guard let n = number(field, String(value.dropFirst(op.count))) else { return nil }
            return isMin ? .number(min: n, max: nil, minOpen: minOpen, maxOpen: false)
                         : .number(min: nil, max: n, minOpen: false, maxOpen: maxOpen)
        }
        let v = value.hasPrefix("=") ? String(value.dropFirst()) : value
        if let dash = v.dropFirst().firstIndex(of: "-") {
            guard let lo = number(field, String(v[..<dash])), let hi = number(field, String(v[v.index(after: dash)...])) else { return nil }
            return .number(min: min(lo, hi), max: max(lo, hi), minOpen: false, maxOpen: false)
        }
        guard let n = number(field, v) else { return nil }
        return .number(min: n, max: n, minOpen: false, maxOpen: false)
    }

    /// Sample rates under 1000 are kHz (`44.1`, `96k`); lengths are minutes, `m:ss` or with an `s`/`m`/`h` unit.
    static func number(_ field: Field, _ raw: String) -> Double? {
        var s = raw.lowercased()
        switch field {
        case .rate:
            if s.hasSuffix("khz") { s.removeLast(3) } else if s.hasSuffix("hz") { s.removeLast(2) } else if s.hasSuffix("k") { s.removeLast() }
            guard let n = Double(s), n > 0 else { return nil }
            return n < 1000 ? (n * 1000).rounded() : n
        case .length:
            if let colon = s.firstIndex(of: ":") {
                guard let m = Double(s[..<colon]), let sec = Double(s[s.index(after: colon)...]) else { return nil }
                return m * 60 + sec
            }
            var unit = 60.0
            if s.hasSuffix("s") { unit = 1; s.removeLast() } else if s.hasSuffix("m") { s.removeLast() } else if s.hasSuffix("h") { unit = 3600; s.removeLast() }
            return Double(s).map { $0 * unit }
        default:
            return Double(s)
        }
    }
}

/// One track as the query sees it: folded text fields plus history and user state.
public struct QueryTrack: Sendable {
    public let metadata: TrackMetadata
    public let plays: Int
    public let liked: Bool
    public let rating: Int?
    let artist: String, albumArtist: String, album: String, title: String, genre: String, composer: String, path: String
    let format: String
    let year: Int?
    let words: String

    public init(_ m: TrackMetadata, plays: Int = 0, liked: Bool = false, rating: Int? = nil) {
        metadata = m
        self.plays = plays
        self.liked = liked
        self.rating = rating
        let fold = LibraryQuery.fold
        artist = fold(m.artist ?? "")
        albumArtist = fold(m.albumArtist ?? "")
        album = fold(m.album ?? "")
        title = fold(m.title ?? "")
        genre = fold(m.genre ?? "")
        composer = fold(m.composer ?? "")
        path = fold(m.path)
        format = fold("\(m.format?.codec ?? "") \((m.path as NSString).pathExtension)")
        year = m.year.flatMap(QueryTrack.year)
        words = [title, artist, albumArtist, album, path].joined(separator: " ")
    }

    static func year(_ s: String) -> Int? {
        var digits = 0, value = 0
        for c in s.utf8 {
            if c >= 0x30, c <= 0x39 {
                value = value * 10 + Int(c - 0x30)
                digits += 1
                if digits == 4 { return value }
            } else {
                digits = 0; value = 0
            }
        }
        return nil
    }

    func matches(_ c: LibraryQuery.Condition) -> Bool {
        c.negated != test(c)
    }

    private func test(_ c: LibraryQuery.Condition) -> Bool {
        let m = metadata
        switch c.test {
        case .flag(let f):
            let rate = m.format?.sampleRate ?? 0, bits = m.format?.bitDepth ?? 0
            switch f {
            case .liked: return liked
            case .lossless: return m.format?.lossless == true
            case .lossy: return m.format.map { !$0.lossless } ?? false
            case .hires: return bits > 16 || rate > 48000
            case .played: return plays > 0
            case .unplayed: return plays == 0
            case .rated: return rating != nil
            }
        case .contains(let alts):
            return texts(c.field).contains { t in alts.contains { t.contains($0) } }
        case .equals(let alts):
            return texts(c.field).contains { t in alts.contains(t) }
        case let .number(lo, hi, minOpen, maxOpen):
            guard let v = number(c.field) else { return false }
            if let lo, minOpen ? v <= lo : v < lo { return false }
            if let hi, maxOpen ? v >= hi : v > hi { return false }
            return true
        }
    }

    private func texts(_ f: LibraryQuery.Field) -> [String] {
        switch f {
        case .artist: return [artist, albumArtist]
        case .album: return [album]
        case .title: return [title]
        case .genre: return [genre]
        case .composer: return [composer]
        case .path: return [path]
        case .format: return format.split(separator: " ").map(String.init)
        default: return []
        }
    }

    private func number(_ f: LibraryQuery.Field) -> Double? {
        switch f {
        case .year: return year.map(Double.init)
        case .rate: return metadata.format.map(\.sampleRate)
        case .bits: return metadata.format.flatMap { $0.bitDepth > 0 ? Double($0.bitDepth) : nil }
        case .length: return metadata.duration > 0 ? metadata.duration : nil
        case .plays: return Double(plays)
        case .rating: return rating.map(Double.init)
        default: return nil
        }
    }
}

public struct LibraryQueryIndex: Sendable {
    public let tracks: [QueryTrack]

    public init(_ tracks: [QueryTrack]) {
        self.tracks = tracks
    }

    /// Indices of tracks passing every filter. With `literalWords`, free words must also appear
    /// in title, artist, album or path; otherwise they are left to a fuzzy matcher.
    public func matches(_ q: LibraryQuery, literalWords: Bool) -> [Int] {
        let words = literalWords ? q.words.map(LibraryQuery.fold) : []
        return tracks.indices.filter { i in
            let t = tracks[i]
            return q.conditions.allSatisfy(t.matches)
                && !q.excludedWords.contains { t.words.contains($0) }
                && words.allSatisfy { t.words.contains($0) }
        }
    }

    /// Album artist, year, album, disc, track: whole albums in order, so playback stays gapless. Untagged tracks go last.
    public func albumOrder(_ indices: [Int]) -> [Int] {
        indices.sorted { a, b in
            let x = tracks[a], y = tracks[b]
            let xa = x.albumArtist.isEmpty ? x.artist : x.albumArtist, ya = y.albumArtist.isEmpty ? y.artist : y.albumArtist
            if xa != ya { return xa.isEmpty != ya.isEmpty ? ya.isEmpty : xa < ya }
            if x.year != y.year { return (x.year ?? .max) < (y.year ?? .max) }
            if x.album != y.album { return x.album < y.album }
            let xd = x.metadata.discNumber ?? 0, yd = y.metadata.discNumber ?? 0
            if xd != yd { return xd < yd }
            let xt = x.metadata.trackNumber ?? 0, yt = y.metadata.trackNumber ?? 0
            if xt != yt { return xt < yt }
            return x.path < y.path
        }
    }
}

/// A command line in the palette: `add a:metallica`, `next g:jazz`, `play y:<1970`, `pl Thrash a:metallica`.
public struct LibraryCommand: Sendable, Equatable {
    public enum Verb: String, CaseIterable, Sendable {
        case add, next, play, playlist

        public var keys: [String] { self == .playlist ? ["pl", "playlist"] : [rawValue] }

        public var usage: String {
            switch self {
            case .add: return "add QUERY"
            case .next: return "next QUERY"
            case .play: return "play QUERY"
            case .playlist: return "pl NAME QUERY"
            }
        }

        public var summary: String {
            switch self {
            case .add: return "Add matching tracks to the end of the queue"
            case .next: return "Play matching tracks next"
            case .play: return "Replace the queue with matching tracks and play"
            case .playlist: return "Append matching tracks to a playlist, created if missing"
            }
        }

        static let byKey: [String: Verb] = Dictionary(uniqueKeysWithValues: allCases.flatMap { v in v.keys.map { ($0, v) } })
    }

    public var verb: Verb
    public var playlist: String?
    public var query: LibraryQuery

    /// Nil unless the line starts with a verb followed by a space, so typing a command name still searches commands.
    public static func parse(_ line: String) -> LibraryCommand? {
        var s = Substring(line.drop { $0.isWhitespace })
        if s.first == ":" { s = s.dropFirst() }
        guard let space = s.firstIndex(where: \.isWhitespace), let verb = Verb.byKey[s[..<space].lowercased()] else { return nil }
        var rest = String(s[space...])
        var name: String?
        if verb == .playlist {
            let tokens = LibraryQuery.tokens(rest)
            guard let first = tokens.first else { return LibraryCommand(verb: verb, playlist: nil, query: LibraryQuery("")) }
            name = first.text
            rest = String(rest.drop { $0.isWhitespace })
            let skip = first.quoted ? rest.dropFirst().drop { $0 != "\"" }.dropFirst() : rest.drop { !$0.isWhitespace }
            rest = String(skip)
        }
        return LibraryCommand(verb: verb, playlist: name, query: LibraryQuery(rest))
    }
}
