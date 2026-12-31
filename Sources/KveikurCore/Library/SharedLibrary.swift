import CryptoKit
import Foundation

/// Tags and lyrics of the music that lies next to the sync folder ("Music" for "Music/Kveikur"), so a device can
/// show, search and find lyrics for tracks it has not downloaded. Each device writes its own index snapshot; tracks
/// are named by their path inside that music folder. The live SQLite index never goes into a synced folder.
public final class SharedLibrary: @unchecked Sendable {
    private struct Snapshot: Codable {
        var version = 1
        var tracks: [TrackMetadata]
    }

    private static let suffix = ".library"

    private let deviceID: String
    private let lock = NSLock()
    /// Held while snapshots are read or written, so lookups never wait for the disk.
    private let work = NSLock()
    private var folder: URL?
    private var base = ""
    private var snapshots: [String: (modified: Date, tracks: [String: TrackMetadata])] = [:]
    private var publishedRevision: Int?
    private var incomplete = false

    public init(deviceID: String) {
        self.deviceID = deviceID
    }

    /// Set by `DeviceSync`; nil forgets what other devices shared.
    public func setFolder(_ url: URL?) {
        lock.withLock {
            guard folder != url else { return }
            folder = url
            base = url.map { $0.standardizedFileURL.deletingLastPathComponent().path.pathKey + "/" } ?? ""
            snapshots = [:]
            publishedRevision = nil
            incomplete = false
        }
    }

    /// A snapshot of another device is still being downloaded; `refresh` has to be called again.
    public var isIncomplete: Bool { lock.withLock { incomplete } }

    private func relativePath(_ path: String) -> String? {
        let key = path.pathKey
        return lock.withLock { !base.isEmpty && key.hasPrefix(base) ? String(key.dropFirst(base.count)) : nil }
    }

    // MARK: Index

    /// Reads snapshots that changed since the last call; true when there are new ones.
    @discardableResult
    public func refresh() -> Bool {
        work.lock()
        defer { work.unlock() }
        guard let root = lock.withLock({ folder }) else { return false }
        let dir = root.appendingPathComponent("index", isDirectory: true)
        let names = SharedFolder.names(in: dir).filter { $0.hasSuffix(Self.suffix) && $0 != deviceID + Self.suffix }
        var changed = false
        var missing = false
        for name in names {
            let url = dir.appendingPathComponent(name)
            let modified = SharedFolder.modified(url)
            if let modified, lock.withLock({ snapshots[name]?.modified }) == modified { continue }
            guard let modified, let data = SharedFolder.read(url) else { missing = true; continue }
            let tracks = Self.decode(data)
            lock.withLock {
                guard folder == root else { return }
                snapshots[name] = (modified, Dictionary(tracks.map { ($0.path.pathKey, $0) }, uniquingKeysWith: { a, _ in a }))
                changed = true
            }
        }
        lock.withLock { if folder == root { incomplete = missing } }
        return changed
    }

    /// Tags another device read from exactly this version of the file.
    public func lookup(_ url: URL, mtime: Double, size: Int64) -> TrackMetadata? {
        guard let path = relativePath(url.path) else { return nil }
        // Sync services may round modification dates.
        let hit = lock.withLock { snapshots.values.lazy.compactMap { $0.tracks[path] }.first { $0.size == size && abs($0.mtime - mtime) < 2 } }
        guard var m = hit else { return nil }
        m.path = url.path
        m.mtime = mtime
        return m
    }

    public func lookup(_ url: URL) -> TrackMetadata? {
        guard relativePath(url.path) != nil else { return nil }
        if CueTrackRef.isCue(url) { return MetadataReader.cueStamp(url).flatMap { lookup(url, mtime: $0.mtime, size: $0.size) } }
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return lookup(url, mtime: (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0, size: (a[.size] as? NSNumber)?.int64Value ?? 0)
    }

    /// Writes this device's snapshot; false when the index did not change since the last one.
    @discardableResult
    public func publish(_ library: LibraryStore) -> Bool {
        work.lock()
        defer { work.unlock() }
        let revision = library.revision
        guard let root = lock.withLock({ publishedRevision == revision ? nil : folder }) else { return false }
        let tracks = library.allTracks().compactMap { t -> TrackMetadata? in
            guard let path = relativePath(t.path) else { return nil }
            var t = t
            t.path = path
            return t
        }
        guard !tracks.isEmpty, let data = Self.encode(tracks) else { return false }
        let url = root.appendingPathComponent("index", isDirectory: true).appendingPathComponent(deviceID + Self.suffix)
        do {
            if SharedFolder.read(url) != data { try SharedFolder.write(data, to: url) }
            lock.withLock { if folder == root { publishedRevision = revision } }
            return true
        } catch {
            NSLog("Kveikur: could not share the index: \(error)")
            return false
        }
    }

    private static func encode(_ tracks: [TrackMetadata]) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let json = try? encoder.encode(Snapshot(tracks: tracks)) else { return nil }
        return try? (json as NSData).compressed(using: .zlib) as Data
    }

    private static func decode(_ data: Data) -> [TrackMetadata] {
        guard let json = try? (data as NSData).decompressed(using: .zlib) as Data,
              let s = try? JSONDecoder().decode(Snapshot.self, from: json), s.version == 1 else { return [] }
        return s.tracks
    }

    // MARK: Lyrics

    var lyricsFolder: URL? { lock.withLock { folder }?.appendingPathComponent("lyrics", isDirectory: true) }

    /// Where devices keep the lyrics of `url`; nil for music outside the shared folder.
    func lyricsFile(for url: URL) -> URL? {
        guard let path = relativePath(url.path), let dir = lyricsFolder else { return nil }
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(digest + ".lrc")
    }
}
