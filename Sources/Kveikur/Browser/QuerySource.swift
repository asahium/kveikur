import Foundation
import KveikurCore

/// The library as the query palettes see it: filters, fuzzy ranking with the same keys as track search,
/// and the rows `:add …` shows before it runs.
struct QuerySource: Sendable {
    let index: LibraryQueryIndex
    private let fuzzy: FuzzyIndex<Int>

    init(_ index: LibraryQueryIndex) {
        self.index = index
        fuzzy = FuzzyIndex(items: Array(index.tracks.indices)) { Self.key(index.tracks[$0].metadata) }
    }

    static func load(library: LibraryStore, state: UserState) -> QuerySource {
        let plays = library.playCounts()
        let tracks = library.allTracks().map { m in
            QueryTrack(m, plays: plays[m.path.pathKey] ?? 0,
                       liked: TrackIdentity.trackID(m).map(state.isLiked) ?? false,
                       rating: TrackIdentity.albumID(m).flatMap(state.albumRating))
        }
        return QuerySource(LibraryQueryIndex(tracks))
    }

    // MARK: Rows

    static func key(title: String, artist: String?, album: String?, path: String) -> String {
        let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return "\(title) \(artist ?? "") \(album ?? "") \(folder)"
    }

    static func key(_ m: TrackMetadata) -> String {
        key(title: m.displayTitle, artist: m.artist, album: m.album, path: m.path)
    }

    static func item(_ m: TrackMetadata) -> PaletteItem {
        let sub = [m.artist, m.album].compactMap { $0 }.joined(separator: " — ")
        let folder = ((m.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        return PaletteItem(title: m.displayTitle, subtitle: sub.isEmpty ? folder : sub, detail: m.year ?? "",
                           payload: .track(m.url), key: key(m))
    }

    // MARK: Matching

    /// Every match in album order. Free words rank fuzzily in search and must appear literally in commands.
    func tracks(_ q: LibraryQuery, fuzzyWords: Bool) -> [TrackMetadata] {
        var hits = index.matches(q, literalWords: !fuzzyWords)
        if fuzzyWords, !q.words.isEmpty { hits = fuzzy.rank(q.text, among: hits) }
        return index.albumOrder(hits).map { index.tracks[$0].metadata }
    }

    /// Track search rows once the query has a filter; plain words keep the existing fuzzy search.
    func searchResults(_ q: LibraryQuery) -> PaletteResults {
        let hits = index.matches(q, literalWords: false)
        let ranked = q.words.isEmpty ? index.albumOrder(hits) : fuzzy.rank(q.text, among: hits)
        return PaletteResults(items: ranked.prefix(300).map { Self.item(index.tracks[$0].metadata) }, total: ranked.count)
    }

    /// The first row says what Enter will do; matching tracks follow as a preview.
    func commandResults(_ c: LibraryCommand, line: String, playlists: [String]) -> PaletteResults {
        func hint(_ title: String) -> PaletteResults {
            PaletteResults(items: [PaletteItem(title: title, subtitle: c.verb.summary, detail: "hold ⌘ for syntax",
                                               payload: .fill(line), key: "")], total: 0)
        }
        if c.verb == .playlist, c.playlist == nil { return hint("pl NAME QUERY — type a playlist name, then a query") }
        if !c.query.problems.isEmpty { return hint("⚠︎ " + c.query.problems.joined(separator: ", ")) }
        if c.query.isEmpty { return hint("\(c.verb.usage) — type a query, e.g. a:metallica y:<1990") }
        let tracks = tracks(c.query, fuzzyWords: false)
        guard !tracks.isEmpty else { return hint("No tracks match") }
        let n = Self.count(tracks.count, "track")
        let title: String
        switch c.verb {
        case .add: title = "Add \(n) to the queue"
        case .next: title = "Play \(n) next"
        case .play: title = "Play \(n), replacing the queue"
        case .playlist:
            let name = c.playlist ?? ""
            let exists = playlists.contains { $0.compare(name, options: .caseInsensitive) == .orderedSame }
            title = exists ? "Add \(n) to playlist \(name)" : "Create playlist \(name) with \(n)"
        }
        let albums = Set(tracks.map { ($0.path as NSString).deletingLastPathComponent }).count
        let length = tracks.reduce(0) { $0 + $1.duration }
        let action = PaletteItem(title: title, subtitle: "\(Self.count(albums, "folder")) · \(Self.length(length))",
                                 detail: "↩", payload: .run(line), key: "")
        return PaletteResults(items: [action] + tracks.prefix(200).map(Self.item), total: tracks.count)
    }

    static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

    static func length(_ t: TimeInterval) -> String {
        let m = Int(t / 60)
        return m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(m) min"
    }
}

/// Built on first use, off the main thread, so opening a palette stays as fast as before.
final class LazyQuerySource: @unchecked Sendable {
    private let lock = NSLock()
    private var value: QuerySource?
    private let make: @Sendable () -> QuerySource

    init(_ make: @escaping @Sendable () -> QuerySource) {
        self.make = make
    }

    func get() -> QuerySource {
        lock.lock()
        defer { lock.unlock() }
        if let value { return value }
        let v = make()
        value = v
        return v
    }
}

/// Whether a palette command title (`Play / pause`, `Add to queue`) covers every word typed,
/// so `play pause` still finds the command before the `play QUERY` verb.
func commandTitleMatches(_ title: String, words: [String]) -> Bool {
    let titleWords = LibraryQuery.fold(title).split { !$0.isLetter && !$0.isNumber }
    return !words.isEmpty && words.allSatisfy { w in titleWords.contains { $0.hasPrefix(LibraryQuery.fold(w)) } }
}
