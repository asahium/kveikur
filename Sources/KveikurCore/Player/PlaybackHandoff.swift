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
    public var sourceDeviceID: String
    public var generation: Int
    public var at: Date

    public init(by: String, sourceDeviceID: String, generation: Int, at: Date) {
        self.by = by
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
            let named = roots.filter { track.rootName == nil || $0.name == track.rootName }
            for root in named + roots.filter({ root in !named.contains(root) }) {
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
        guard path == base || path.hasPrefix(base + "/") else { return nil }
        return String(path.dropFirst(base.count + 1))
    }
}

public final class PlaybackHandoffStore: @unchecked Sendable {
    public let folder: URL
    public let deviceID: String
    private let lock = NSLock()
    private var sharedFolder: URL?
    private var generation: Int

    public init(folder: URL, deviceID: String, sharedFolder: URL? = nil) {
        self.folder = folder
        self.deviceID = deviceID
        self.sharedFolder = sharedFolder
        generation = Self.read(Self.deviceFile(deviceID), in: [folder, sharedFolder].compactMap { $0 })?.generation ?? 0
    }

    public func setSharedFolder(_ url: URL?) {
        lock.lock()
        sharedFolder = url?.standardizedFileURL == folder.standardizedFileURL ? nil : url?.standardizedFileURL
        lock.unlock()
    }

    public func publish(_ offer: PlaybackOffer) throws {
        try locked {
            guard offer.deviceID == deviceID else { return }
            if taken(offer.deviceID, generation: offer.generation) { return }
            generation = max(generation, offer.generation)
            try write(offer, name: Self.deviceFile(deviceID))
        }
    }

    @discardableResult
    public func publish(name: String, playing: Bool, index: Int, time: TimeInterval, tracks: [HandoffTrack], at: Date = Date()) throws -> PlaybackOffer {
        let offer = PlaybackOffer(deviceID: deviceID, deviceName: name, generation: generation + 1, writtenAt: at,
                                  playing: playing, index: index, time: time, tracks: tracks)
        try publish(offer)
        return offer
    }

    public func claim(_ offer: PlaybackOffer, at: Date = Date()) throws {
        let claim = HandoffClaim(by: deviceID, sourceDeviceID: offer.deviceID, generation: offer.generation, at: at)
        try locked { try write(claim, name: Self.claimFile(deviceID)) }
    }

    /// Newest offer from another device that nobody has claimed.
    public func incoming(now: Date = Date()) -> PlaybackOffer? {
        locked {
            let folders = readFolders()
            let claims = Self.claims(in: folders)
            return Self.offers(in: folders)
                .filter { offer in
                    offer.deviceID != deviceID && !claims.contains { $0.sourceDeviceID == offer.deviceID && $0.generation == offer.generation }
                }
                .filter { now.timeIntervalSince($0.writtenAt) < 86_400 }
                .max { $0.writtenAt < $1.writtenAt }
        }
    }

    /// Another device claimed the snapshot we last published.
    public func wasClaimed() -> Bool {
        locked {
            guard let mine = Self.read(Self.deviceFile(deviceID), in: readFolders()) else { return false }
            return taken(mine.deviceID, generation: mine.generation)
        }
    }

    private func taken(_ source: String, generation: Int) -> Bool {
        Self.claims(in: readFolders()).contains { $0.by != deviceID && $0.sourceDeviceID == source && $0.generation == generation }
    }

    private func readFolders() -> [URL] {
        [sharedFolder, folder].compactMap { $0 }
    }

    private func write<T: Encodable>(_ value: T, name: String) throws {
        let data = try Self.encoder.encode(value)
        for folder in [folder, sharedFolder].compactMap({ $0 }) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: folder.appendingPathComponent(name), options: .atomic)
        }
    }

    private static func deviceFile(_ id: String) -> String { "device-\(safe(id)).json" }
    private static func claimFile(_ id: String) -> String { "claim-\(safe(id)).json" }

    private static func safe(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        return id.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
    }

    private static func offers(in folders: [URL]) -> [PlaybackOffer] {
        var byID: [String: PlaybackOffer] = [:]
        for folder in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where name.hasPrefix("device-") && name.hasSuffix(".json") {
                guard let offer = read(name, in: [folder]) else { continue }
                if let current = byID[offer.deviceID], current.generation >= offer.generation { continue }
                byID[offer.deviceID] = offer
            }
        }
        return Array(byID.values)
    }

    private static func claims(in folders: [URL]) -> [HandoffClaim] {
        var byWriter: [String: HandoffClaim] = [:]
        for folder in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            for name in names where name.hasPrefix("claim-") && name.hasSuffix(".json") {
                guard let claim = readClaim(name, in: folder) else { continue }
                if let current = byWriter[claim.by], current.at >= claim.at { continue }
                byWriter[claim.by] = claim
            }
        }
        return Array(byWriter.values)
    }

    private static func read(_ name: String, in folders: [URL]) -> PlaybackOffer? {
        for folder in folders {
            if let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
               let offer = try? decoder.decode(PlaybackOffer.self, from: data) {
                return offer
            }
        }
        return nil
    }

    private static func readClaim(_ name: String, in folder: URL) -> HandoffClaim? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
        return try? decoder.decode(HandoffClaim.self, from: data)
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

private extension PlaybackHandoffStore {
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
