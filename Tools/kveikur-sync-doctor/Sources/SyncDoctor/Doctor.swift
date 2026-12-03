import Foundation
import KveikurCore

/// Read-only look at a sync folder (`queue/` and `state/` inside it) and at the local state copy.
/// Files are read with plain reads: no file coordination and no iCloud download requests, so nothing changes on disk.
public enum Doctor {
    public static let staleAfter: TimeInterval = 86_400
    /// Offers dated further ahead than this are reported as clock skew.
    public static let skewTolerance: TimeInterval = 300

    public static func diagnose(syncFolder: URL?, localState: URL, now: Date = Date()) -> Report {
        var report = Report(syncFolder: syncFolder, localState: localState, now: now)
        var shared = LoadedState()
        if let syncFolder {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            report.folderExists = fm.fileExists(atPath: syncFolder.path, isDirectory: &isDir) && isDir.boolValue
            if report.folderExists {
                scanQueue(syncFolder.appendingPathComponent("queue", isDirectory: true), into: &report, now: now)
                shared = scanState(syncFolder.appendingPathComponent("state", isDirectory: true), area: "state", into: &report)
                report.sharedDevices = deviceSummaries(report, shared)
            }
        }
        let local = scanState(localState, area: "local", into: &report)
        report.localCounts = local.counts
        report.sharedCounts = shared.counts
        if report.folderExists { report.comparison = compare(local: local, shared: shared) }
        return report
    }

    // MARK: Names

    struct Entry {
        var raw: String
        var name: String
        var placeholder: Bool
    }

    static func entries(in folder: URL) -> [Entry] {
        let raw = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        return raw.map { name in
            guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > ".icloud".count + 1 else {
                return Entry(raw: name, name: name, placeholder: false)
            }
            return Entry(raw: name, name: String(name.dropFirst().dropLast(".icloud".count)), placeholder: true)
        }
    }

    static func isRecognized(_ name: String) -> Bool {
        ["likes.json", "ratings.json", "playlists.json"].contains(name)
            || (name.hasPrefix("device-") && name.hasSuffix(".json"))
            || (name.hasPrefix("claim-") && name.hasSuffix(".json"))
            || (name.hasPrefix("history-") && name.hasSuffix(".jsonl"))
    }

    /// `likes 2.json` is the copy iCloud keeps when two devices wrote `likes.json` at once.
    static func conflictOriginal(_ name: String) -> String? {
        guard let dot = name.lastIndex(of: "."), name[dot...] == ".json" || name[dot...] == ".jsonl" else { return nil }
        let stem = name[..<dot]
        guard let space = stem.lastIndex(of: " "), Int(stem[stem.index(after: space)...]) != nil else { return nil }
        let original = String(stem[..<space]) + String(name[dot...])
        return isRecognized(original) ? original : nil
    }

    /// File names keep the device ID with everything but letters, digits and "-" replaced.
    static func safe(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        return id.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
    }

    /// `history-<device>-<year>.jsonl`
    static func parseHistoryName(_ name: String) -> (device: String, year: Int)? {
        guard name.hasPrefix("history-"), name.hasSuffix(".jsonl") else { return nil }
        let body = name.dropFirst("history-".count).dropLast(".jsonl".count)
        guard let dash = body.lastIndex(of: "-"), let year = Int(body[body.index(after: dash)...]), dash != body.startIndex else { return nil }
        return (String(body[..<dash]), year)
    }

    private static let offerDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()

    // MARK: Queue folder

    private static func scanQueue(_ folder: URL, into report: inout Report, now: Date) {
        var isDir: ObjCBool = false
        report.queueExists = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue
        guard report.queueExists else { return }
        var offers: [String: (offer: PlaybackOffer, file: String)] = [:]
        var claims: [(file: String, claim: HandoffClaim)] = []
        for entry in entries(in: folder) {
            let label = "queue/" + entry.name
            if entry.placeholder { report.placeholders.append(label) }
            if conflictOriginal(entry.name) != nil { report.conflicts.append(label); continue }
            guard !entry.placeholder, entry.name.hasSuffix(".json") else { continue }
            let url = folder.appendingPathComponent(entry.raw)
            if entry.name.hasPrefix("device-") {
                switch decode(PlaybackOffer.self, url, offerDecoder) {
                case .success(let offer):
                    let id = String(entry.name.dropFirst("device-".count).dropLast(".json".count))
                    if safe(offer.deviceID) != id {
                        report.notes.append("queue/\(entry.name): file name does not match its deviceID")
                    }
                    offers[id] = (offer, entry.name)
                case .failure(let reason):
                    report.undecodable.append(Problem(file: label, reason: reason.text))
                }
            } else if entry.name.hasPrefix("claim-") {
                switch decode(HandoffClaim.self, url, offerDecoder) {
                case .success(let claim): claims.append((entry.name, claim))
                case .failure(let reason): report.undecodable.append(Problem(file: label, reason: reason.text))
                }
            }
        }
        for (id, item) in offers.sorted(by: { $0.key < $1.key }) {
            let o = item.offer
            report.offers.append(OfferInfo(id: id, name: o.deviceName, generation: o.generation, writtenAt: o.writtenAt,
                                           playing: o.playing, queueLength: o.tracks.count))
            if now.timeIntervalSince(o.writtenAt) > staleAfter { report.staleOffers.append(id) }
            if o.writtenAt.timeIntervalSince(now) > skewTolerance { report.futureOffers.append(id) }
        }
        for item in claims {
            let claim = item.claim
            let source = offers[safe(claim.sourceDeviceID)]?.offer
            let status: ClaimInfo.Status
            if let source { status = source.generation == claim.generation ? .current : .superseded(offerGeneration: source.generation) }
            else { status = .offerMissing }
            report.claims.append(ClaimInfo(file: item.file, by: claim.byName, source: safe(claim.sourceDeviceID),
                                           generation: claim.generation, at: claim.at, status: status))
        }
    }

    struct Reason: Error {
        var text: String
        init(_ text: String) { self.text = text }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ url: URL, _ decoder: JSONDecoder) -> Result<T, Reason> {
        guard let data = try? Data(contentsOf: url) else { return .failure(Reason("could not be read")) }
        do { return .success(try decoder.decode(type, from: data)) } catch { return .failure(Reason("does not decode (\(describe(error)))")) }
    }

    private static func describe(_ error: Error) -> String {
        guard let e = error as? DecodingError else { return "\(error)" }
        switch e {
        case .dataCorrupted: return "not valid JSON"
        case .keyNotFound(let key, _): return "missing \"\(key.stringValue)\""
        case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx): return "wrong type at \(ctx.codingPath.map(\.stringValue).joined(separator: "."))"
        @unknown default: return "\(e)"
        }
    }

    // MARK: State folder

    struct LoadedState {
        var state = UserState()
        /// Raw likes, kept to compare dates.
        var counts = StateCounts()
        var historyFiles: [String: [Int: Int]] = [:]
        var loaded = false
    }

    private static func scanState(_ folder: URL, area: String, into report: inout Report) -> LoadedState {
        var out = LoadedState()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else { return out }
        out.loaded = true
        let decoder = JSONDecoder()
        for entry in entries(in: folder) {
            let label = "\(area)/" + entry.name
            if entry.placeholder { report.placeholders.append(label) }
            if conflictOriginal(entry.name) != nil { report.conflicts.append(label); continue }
            guard !entry.placeholder, isRecognized(entry.name) else { continue }
            let url = folder.appendingPathComponent(entry.raw)
            switch entry.name {
            case "likes.json":
                switch decode(LikesState.self, url, decoder) {
                case .success(let v): out.state.likes.merge(v)
                case .failure(let r): report.undecodable.append(Problem(file: label, reason: r.text))
                }
            case "ratings.json":
                switch decode([String: AlbumRatingChange].self, url, decoder) {
                case .success(let v): var u = UserState(); u.ratings = v; out.state.merge(u)
                case .failure(let r): report.undecodable.append(Problem(file: label, reason: r.text))
                }
            case "playlists.json":
                switch decode([String: SharedPlaylist].self, url, decoder) {
                case .success(let v): var u = UserState(); u.playlists = v; out.state.merge(u)
                case .failure(let r): report.undecodable.append(Problem(file: label, reason: r.text))
                }
            case _ where entry.name.hasPrefix("history-"):
                guard let data = try? Data(contentsOf: url) else {
                    report.undecodable.append(Problem(file: label, reason: "could not be read")); continue
                }
                var events: [PlaybackEvent] = []
                var bad = 0
                for line in data.split(separator: 0x0A) where !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D }) {
                    if let e = try? decoder.decode(PlaybackEvent.self, from: Data(line)) { events.append(e) } else { bad += 1 }
                }
                if bad > 0 { report.undecodable.append(Problem(file: label, reason: "\(bad) of \(bad + events.count) lines do not decode")) }
                let invalid = events.filter { !$0.isValid }.count
                if invalid > 0 { report.notes.append("\(label): \(invalid) events are not valid (ignored by the app)") }
                out.state.appendAll(events)
                if let (device, year) = parseHistoryName(entry.name) {
                    out.historyFiles[device, default: [:]][year, default: 0] += events.count
                }
            default:
                break
            }
        }
        out.counts = StateCounts(liked: out.state.likes.likedIDs.count, likeEntries: out.state.likes.added.count,
                                 unliked: out.state.likes.removed.count, ratings: out.state.ratings.count,
                                 playlists: out.state.playlists.count, events: out.state.history.count)
        return out
    }

    private static func deviceSummaries(_ report: Report, _ shared: LoadedState) -> [DeviceInfo] {
        var ids = Set(report.offers.map(\.id))
        ids.formUnion(shared.historyFiles.keys)
        return ids.sorted().map { id in
            DeviceInfo(id: id, offer: report.offers.first { $0.id == id },
                       eventsByYear: shared.historyFiles[id] ?? [:])
        }
    }

    // MARK: Local against shared

    private static func compare(local: LoadedState, shared: LoadedState) -> Comparison {
        var c = Comparison(localLoaded: local.loaded, sharedLoaded: shared.loaded)
        guard local.loaded, shared.loaded else { return c }
        let localIDs = Set(local.state.history.map(\.id)), sharedIDs = Set(shared.state.history.map(\.id))
        for e in local.state.history where !sharedIDs.contains(e.id) { c.eventsOnlyLocal[safe(e.deviceID), default: 0] += 1 }
        for e in shared.state.history where !localIDs.contains(e.id) { c.eventsOnlyShared[safe(e.deviceID), default: 0] += 1 }
        let l = local.state.likes, s = shared.state.likes
        for id in Set(l.added.keys).union(l.removed.keys).union(s.added.keys).union(s.removed.keys) {
            if l.isLiked(trackID: id) != s.isLiked(trackID: id) { c.likesDiffer += 1 }
            else if l.added[id] != s.added[id] || l.removed[id] != s.removed[id] { c.likeDatesDiffer += 1 }
        }
        c.ratingsDiffer = Set(local.state.ratings.keys).union(shared.state.ratings.keys)
            .filter { local.state.ratings[$0] != shared.state.ratings[$0] }.count
        c.playlistsDiffer = Set(local.state.playlists.keys).union(shared.state.playlists.keys)
            .filter { local.state.playlists[$0] != shared.state.playlists[$0] }.count
        return c
    }
}

// MARK: - Report

public struct Problem: Equatable {
    public var file: String
    public var reason: String
}

public struct StateCounts: Equatable {
    public var liked = 0, likeEntries = 0, unliked = 0, ratings = 0, playlists = 0, events = 0
}

public struct OfferInfo: Equatable {
    public var id: String
    public var name: String
    public var generation: Int
    public var writtenAt: Date
    public var playing: Bool
    public var queueLength: Int
}

public struct ClaimInfo: Equatable {
    public enum Status: Equatable {
        case current
        case superseded(offerGeneration: Int)
        case offerMissing
    }
    public var file: String
    public var by: String
    public var source: String
    public var generation: Int
    public var at: Date
    public var status: Status
}

public struct DeviceInfo: Equatable {
    public var id: String
    public var offer: OfferInfo?
    public var eventsByYear: [Int: Int]
}

public struct Comparison: Equatable {
    public var localLoaded: Bool
    public var sharedLoaded: Bool
    public var eventsOnlyLocal: [String: Int] = [:]
    public var eventsOnlyShared: [String: Int] = [:]
    /// Tracks liked on one side and not on the other.
    public var likesDiffer = 0
    /// Same liked state, different dates.
    public var likeDatesDiffer = 0
    public var ratingsDiffer = 0
    public var playlistsDiffer = 0

    public var isEmpty: Bool {
        eventsOnlyLocal.isEmpty && eventsOnlyShared.isEmpty && likesDiffer == 0 && likeDatesDiffer == 0
            && ratingsDiffer == 0 && playlistsDiffer == 0
    }
}

public struct Report {
    public var syncFolder: URL?
    public var localState: URL
    public var now: Date
    /// Where the folder came from and the enabled flag; filled in by the command line.
    public var folderSource = ""
    public var syncEnabled: Bool?
    public var folderExists = false
    public var queueExists = false
    public var offers: [OfferInfo] = []
    public var claims: [ClaimInfo] = []
    public var staleOffers: [String] = []
    public var futureOffers: [String] = []
    public var placeholders: [String] = []
    public var conflicts: [String] = []
    public var undecodable: [Problem] = []
    public var notes: [String] = []
    public var sharedCounts = StateCounts()
    public var localCounts = StateCounts()
    public var sharedDevices: [DeviceInfo] = []
    public var comparison: Comparison?

    /// Conflict copies and files that do not decode: what makes the exit code non-zero.
    public var problemCount: Int { conflicts.count + undecodable.count }
}
