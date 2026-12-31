import Foundation

public struct FileStamp: Sendable {
    public let url: URL
    public let mtime: Double
    public let size: Int64

    public init(url: URL, mtime: Double, size: Int64) {
        self.url = url
        self.mtime = mtime
        self.size = size
    }
}

/// Tag lookup for the UI: memory cache, then the index, then the file itself (written back to the index).
public final class MetadataStore: @unchecked Sendable {
    private final class Box {
        let value: TrackMetadata
        init(_ v: TrackMetadata) { value = v }
    }

    private let library: LibraryStore
    private let shared: SharedLibrary?
    private let memory = NSCache<NSString, Box>()

    public init(library: LibraryStore, shared: SharedLibrary? = nil) {
        self.library = library
        self.shared = shared
        memory.countLimit = 4000
    }

    public func cached(_ path: String) -> TrackMetadata? {
        memory.object(forKey: path.pathKey as NSString)?.value
    }

    private func remember(_ m: TrackMetadata) {
        memory.setObject(Box(m), forKey: m.path.pathKey as NSString)
    }

    /// Resolves tags for files of one folder; `update` is called on the main actor in batches.
    public func load(folder: String, files: [FileStamp], update: @escaping @MainActor ([TrackMetadata]) -> Void) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) { [self] in
            let indexed = library.tracks(inFolder: folder)
            var ready: [TrackMetadata] = []
            var received: [TrackMetadata] = []
            var missing: [URL] = []
            for f in files {
                if let m = cached(f.url.path), m.mtime == f.mtime, m.size == f.size { continue }
                if let m = indexed[f.url.path.pathKey], m.mtime == f.mtime, m.size == f.size {
                    remember(m)
                    ready.append(m)
                } else if CloudFile.isDownloaded(f.url) {
                    missing.append(f.url)
                } else if let m = shared?.lookup(f.url, mtime: f.mtime, size: f.size) {
                    remember(m)
                    received.append(m)
                }
            }
            library.upsert(received)
            ready += received
            if !ready.isEmpty {
                let r = ready
                await MainActor.run { update(r) }
            }
            var fresh: [TrackMetadata] = []
            var sent = 0
            await withTaskGroup(of: TrackMetadata?.self) { group in
                var iterator = missing.makeIterator()
                for _ in 0..<4 {
                    guard let u = iterator.next() else { break }
                    group.addTask { await MetadataReader.read(u) }
                }
                for await result in group {
                    if Task.isCancelled { group.cancelAll(); break }
                    if let m = result {
                        remember(m)
                        fresh.append(m)
                    }
                    if fresh.count - sent >= 24 {
                        let r = Array(fresh[sent...])
                        sent = fresh.count
                        await MainActor.run { update(r) }
                    }
                    if let u = iterator.next() { group.addTask { await MetadataReader.read(u) } }
                }
            }
            library.upsert(fresh)
            if sent < fresh.count {
                let tail = Array(fresh[sent...])
                await MainActor.run { update(tail) }
            }
        }
    }

    public func forget(_ paths: [String]) {
        for p in paths { memory.removeObject(forKey: p.pathKey as NSString) }
    }

    /// Re-reads a file after it changed on disk and updates the cache and the index.
    @discardableResult
    public func refresh(_ url: URL) async -> TrackMetadata? {
        forget([url.path])
        guard let m = await MetadataReader.read(url) else { return nil }
        remember(m)
        library.upsert([m])
        return m
    }

    /// A file that is only in iCloud gets the tags another device shared. Without any it is downloaded and read, or,
    /// with `downloading` off, left alone (nil).
    public func metadata(for url: URL, downloading: Bool = true) async -> TrackMetadata? {
        let path = url.path
        if let m = cached(path) { return m }
        if let m = library.track(path: path) {
            remember(m)
            return m
        }
        if !CloudFile.isDownloaded(url) {
            if let m = shared?.lookup(url) {
                remember(m)
                library.upsert([m])
                return m
            }
            guard downloading else { return nil }
        }
        guard let m = await MetadataReader.read(url) else { return nil }
        remember(m)
        library.upsert([m])
        return m
    }
}
