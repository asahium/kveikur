import Foundation

public struct HandoffTrack: Codable, Equatable, Sendable {
    public var path: String
    public var relativePath: String?
    public var rootName: String?
    public var artist: String?
    public var album: String?
    public var title: String?
    public var duration: TimeInterval

    public init(path: String, relativePath: String? = nil, rootName: String? = nil,
                artist: String? = nil, album: String? = nil, title: String? = nil, duration: TimeInterval = 0) {
        self.path = path
        self.relativePath = relativePath
        self.rootName = rootName
        self.artist = artist
        self.album = album
        self.title = title
        self.duration = duration
    }
}

public struct HandoffClaim: Codable, Equatable, Sendable {
    public var by: String
    public var byName: String
    public var sourceDeviceID: String
    public var generation: Int
    public var at: Date

    public init(by: String, byName: String, sourceDeviceID: String, generation: Int, at: Date) {
        self.by = by
        self.byName = byName
        self.sourceDeviceID = sourceDeviceID
        self.generation = generation
        self.at = at
    }
}

/// One device's queue. Devices write only their own file; a claim is a separate file.
public struct PlaybackOffer: Codable, Equatable, Sendable {
    public var deviceID: String
    public var deviceName: String
    public var generation: Int
    public var writtenAt: Date
    public var playing: Bool
    public var index: Int
    public var time: TimeInterval
    public var tracks: [HandoffTrack]

    public init(deviceID: String, deviceName: String, generation: Int, writtenAt: Date, playing: Bool,
                index: Int, time: TimeInterval, tracks: [HandoffTrack]) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.generation = generation
        self.writtenAt = writtenAt
        self.playing = playing
        self.index = index
        self.time = time
        self.tracks = tracks
    }

    /// `later` says nothing this offer doesn't: same queue and state, and the position it predicts.
    public func predicts(_ later: PlaybackOffer) -> Bool {
        guard deviceName == later.deviceName, playing == later.playing, tracks == later.tracks,
              let expected = PlaybackHandoff.resumePoint(self, now: later.writtenAt) else { return false }
        return expected.index == later.index && abs(expected.time - later.time) < 2
    }
}

public struct ResolvedHandoff: Equatable, Sendable {
    public var urls: [URL]
    public var index: Int
    public var time: TimeInterval
}

public struct HandoffRoot: Equatable, Sendable {
    public var name: String
    public var url: URL

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }
}

public enum PlaybackHandoff {
    /// Playing offers move forward by the time since they were written. A known duration advances the queue.
    public static func resumePoint(_ offer: PlaybackOffer, now: Date) -> (index: Int, time: TimeInterval)? {
        guard offer.tracks.indices.contains(offer.index) else { return nil }
        var index = offer.index
        var time = max(0, offer.time)
        guard offer.playing else { return (index, time) }
        var remaining = max(0, now.timeIntervalSince(offer.writtenAt))
        while index < offer.tracks.count {
            let duration = offer.tracks[index].duration
            if duration <= 0 || time + remaining < duration - 0.05 {
                return (index, time + remaining)
            }
            remaining -= max(0, duration - time)
            time = 0
            index += 1
        }
        return nil
    }

    /// Path, then the same relative path under a library root, then artist / album / title.
    public static func resolve(_ track: HandoffTrack, roots: [HandoffRoot],
                               lookup: (String, String?, String) -> URL?) -> URL? {
        let direct = URL(fileURLWithPath: track.path)
        if CueTrackRef.exists(direct) { return direct }
        if let relative = track.relativePath, !relative.isEmpty {
            let named = roots.filter { $0.name == track.rootName }
            for root in named + roots.filter({ !named.contains($0) }) {
                let url = root.url.appendingPathComponent(relative)
                if CueTrackRef.exists(url) { return url }
            }
        }
        guard let artist = track.artist, let title = track.title, !artist.isEmpty, !title.isEmpty,
              let url = lookup(artist, track.album, title), CueTrackRef.exists(url) else { return nil }
        return url
    }

    /// Nil when the track that should be playing cannot be found. Later missing tracks are dropped.
    public static func resolveQueue(_ offer: PlaybackOffer, now: Date, roots: [HandoffRoot],
                                    lookup: (String, String?, String) -> URL?) -> ResolvedHandoff? {
        guard let point = resumePoint(offer, now: now) else { return nil }
        var urls: [URL] = []
        var index: Int?
        for (i, track) in offer.tracks.enumerated() {
            guard let url = resolve(track, roots: roots, lookup: lookup) else { continue }
            if i == point.index { index = urls.count }
            urls.append(url)
        }
        guard let index else { return nil }
        return ResolvedHandoff(urls: urls, index: index, time: point.time)
    }

    public static func relativePath(of url: URL, root: URL) -> String? {
        let path = url.standardizedFileURL.path
        let base = root.standardizedFileURL.path
        guard path.hasPrefix(base + "/") else { return nil }
        return String(path.dropFirst(base.count + 1))
    }

    /// Artist + album + title, falling back to artist + title; the index is built once per lookup.
    public static func tagLookup(_ rows: [SearchRow]) -> (String, String?, String) -> URL? {
        var full: [String: String] = [:]
        var loose: [String: String] = [:]
        for r in rows {
            guard let artist = r.artist, let title = r.title else { continue }
            let a = normalize(artist), t = normalize(title)
            full["\(a)|\(normalize(r.album ?? ""))|\(t)"] = full["\(a)|\(normalize(r.album ?? ""))|\(t)"] ?? r.path
            loose["\(a)|\(t)"] = loose["\(a)|\(t)"] ?? r.path
        }
        return { artist, album, title in
            let a = normalize(artist), t = normalize(title)
            let path = album.flatMap { full["\(a)|\(normalize($0))|\(t)"] } ?? loose["\(a)|\(t)"]
            return path.map { URL(fileURLWithPath: $0) }
        }
    }

    private static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}

/// Offers and claims in the shared folder. Nothing is read or written until a folder is set; unchanged files
/// are not decoded again, and a snapshot the last one predicts is not written at all.
public final class PlaybackHandoffStore: @unchecked Sendable {
    public let deviceID: String
    private let lock = NSLock()
    private var folder: URL?
    private var lastPublished: PlaybackOffer?
    private var cache: [String: (modified: Date, data: Data)] = [:]

    public init(deviceID: String, folder: URL? = nil) {
        self.deviceID = deviceID
        setFolder(folder)
    }

    public func setFolder(_ url: URL?) {
        locked {
            folder = url?.standardizedFileURL
            cache = [:]
            lastPublished = folder.flatMap { read(Self.deviceFile(deviceID), in: $0) }
        }
    }

    /// Writes a new generation unless `force` is false and the last offer already predicts this one.
    @discardableResult
    public func publish(name: String, playing: Bool, index: Int, time: TimeInterval, tracks: [HandoffTrack],
                        at: Date = Date(), force: Bool = false) throws -> PlaybackOffer? {
        try locked {
            guard let folder else { return nil }
            var offer = PlaybackOffer(deviceID: deviceID, deviceName: name, generation: (lastPublished?.generation ?? 0) + 1,
                                      writtenAt: at, playing: playing, index: index, time: time, tracks: tracks)
            if !force, let last = lastPublished, last.predicts(offer) { return last }
            offer.generation = max(offer.generation, (read(Self.deviceFile(deviceID), in: folder)?.generation ?? 0) + 1)
            try SharedFolder.write(Self.encoder.encode(offer), to: folder.appendingPathComponent(Self.deviceFile(deviceID)))
            lastPublished = offer
            return offer
        }
    }

    public func claim(_ offer: PlaybackOffer, name: String, at: Date = Date()) throws {
        try locked {
            guard let folder else { return }
            let claim = HandoffClaim(by: deviceID, byName: name, sourceDeviceID: offer.deviceID, generation: offer.generation, at: at)
            try SharedFolder.write(Self.encoder.encode(claim), to: folder.appendingPathComponent(Self.claimFile(deviceID)))
        }
    }

    /// Newest unclaimed offer from another device that can still be resumed, playing or written after `after`.
    public func incoming(now: Date = Date(), after: Date = .distantPast) -> PlaybackOffer? {
        locked {
            guard let folder else { return nil }
            let names = SharedFolder.names(in: folder)
            let claims = self.claims(names, in: folder)
            return names.filter { $0.hasPrefix("device-") && $0.hasSuffix(".json") && $0 != Self.deviceFile(deviceID) }
                .compactMap { read($0, in: folder) }
                .filter { offer in
                    !claims.contains { $0.sourceDeviceID == offer.deviceID && $0.generation == offer.generation }
                        && now.timeIntervalSince(offer.writtenAt) < 86_400
                        && (offer.playing || offer.writtenAt > after)
                        && PlaybackHandoff.resumePoint(offer, now: now) != nil
                }
                .max { $0.writtenAt < $1.writtenAt }
        }
    }

    /// Another device's claim on the offer this device published last.
    public func claimOfMine() -> HandoffClaim? {
        locked {
            guard let folder, let mine = lastPublished else { return nil }
            return claims(SharedFolder.names(in: folder), in: folder)
                .first { $0.by != deviceID && $0.sourceDeviceID == deviceID && $0.generation == mine.generation }
        }
    }

    private func claims(_ names: [String], in folder: URL) -> [HandoffClaim] {
        names.filter { $0.hasPrefix("claim-") && $0.hasSuffix(".json") }
            .compactMap { data($0, in: folder).flatMap { try? Self.decoder.decode(HandoffClaim.self, from: $0) } }
    }

    private func read(_ name: String, in folder: URL) -> PlaybackOffer? {
        data(name, in: folder).flatMap { try? Self.decoder.decode(PlaybackOffer.self, from: $0) }
    }

    private func data(_ name: String, in folder: URL) -> Data? {
        let url = folder.appendingPathComponent(name)
        guard let modified = SharedFolder.modified(url) else { return SharedFolder.read(url) }
        if let hit = cache[name], hit.modified == modified { return hit.data }
        guard let data = SharedFolder.read(url) else { return nil }
        cache[name] = (modified, data)
        return data
    }

    private static func deviceFile(_ id: String) -> String { "device-\(safe(id)).json" }
    private static func claimFile(_ id: String) -> String { "claim-\(safe(id)).json" }

    private static func safe(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        return id.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()
}
