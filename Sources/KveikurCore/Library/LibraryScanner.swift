import Foundation
#if os(macOS)
import CoreServices
#endif

public struct ScanProgress: Sendable {
    public var running: Bool
    public var processed: Int
    public var total: Int
}

/// Incremental scanner: walks roots, reads tags only for new or changed files. Files that are only in iCloud
/// are never opened: they get the tags another device shared, keep the ones indexed before, or wait for the download.
/// Scans run one after another; a full scan cancels the ones queued before it.
public final class LibraryScanner: @unchecked Sendable {
    private let store: LibraryStore
    private let shared: SharedLibrary?
    private let isDownloaded: @Sendable (URL) -> Bool
    private var task: Task<Void, Never>?
    public var onProgress: (@MainActor (ScanProgress) -> Void)?
    public var onFinished: (@MainActor () -> Void)?

    public init(store: LibraryStore, shared: SharedLibrary? = nil,
                isDownloaded: @escaping @Sendable (URL) -> Bool = { CloudFile.isDownloaded($0) }) {
        self.store = store
        self.shared = shared
        self.isDownloaded = isDownloaded
    }

    public func scan(roots: [URL]) {
        task?.cancel()
        let store = store
        let shared = shared, isDownloaded = isDownloaded
        let progress = onProgress
        enqueue {
            shared?.refresh()
            for root in roots {
                if Task.isCancelled { return }
                let path = root.standardizedFileURL.path
                await Self.scanTree(path, root: path, skipKnown: false, store: store, shared: shared, isDownloaded: isDownloaded,
                                    progress: progress)
            }
        }
    }

    /// Rescans directories reported by `FolderWatcher`, each paired with its library root. Subfolders already
    /// in the index are skipped: FSEvents reports them on their own when their contents change.
    public func scan(directories: [(dir: String, root: String)]) {
        guard !directories.isEmpty else { return }
        let store = store
        let shared = shared, isDownloaded = isDownloaded
        let progress = onProgress
        enqueue {
            for (dir, root) in directories {
                if Task.isCancelled { return }
                await Self.scanTree(dir, root: root, skipKnown: true, store: store, shared: shared, isDownloaded: isDownloaded,
                                    progress: progress)
            }
        }
    }

    private func enqueue(_ body: @escaping @Sendable () async -> Void) {
        let previous = task
        let progress = onProgress
        let finished = onFinished
        task = Task.detached(priority: .utility) {
            await withTaskCancellationHandler {
                await previous?.value
            } onCancel: {
                previous?.cancel()
            }
            if Task.isCancelled { return }
            await body()
            if Task.isCancelled { return }
            await MainActor.run {
                progress?(ScanProgress(running: false, processed: 0, total: 0))
                finished?()
            }
        }
    }

    private static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

    /// Whether an ancestor of `path` strictly below `top` is in `dirs` (all path keys).
    private static func isUnder(_ path: String, _ dirs: Set<String>, top: String) -> Bool {
        guard !dirs.isEmpty else { return false }
        var d = parent(path)
        while d.utf8.count > top.utf8.count {
            if dirs.contains(d) { return true }
            d = parent(d)
        }
        return false
    }

    private static func scanTree(_ top: String, root rootPath: String, skipKnown: Bool, store: LibraryStore,
                                 shared: SharedLibrary?, isDownloaded: @Sendable (URL) -> Bool,
                                 progress: (@MainActor (ScanProgress) -> Void)?) async {
        // An unmounted volume must not empty the index.
        guard FileManager.default.fileExists(atPath: rootPath) else { return }
        let topKey = top.pathKey
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]
        let known = skipKnown ? store.folders(under: top) : []
        var existing = store.stamps(underRoot: top)
        var changed: [URL] = []
        var received: [TrackMetadata] = []
        var folders = Set<String>()
        var skipped = Set<String>()
        var files: [(URL, Double, Int64)] = []
        var cues: [URL] = []

        func addChain(_ start: String) {
            var dir = start
            while dir.utf8.count >= rootPath.utf8.count, folders.insert(dir).inserted {
                dir = parent(dir)
            }
        }

        // A missing directory (deleted or renamed) walks as empty, so its tracks and folders are dropped.
        if let walker = FileManager.default.enumerator(at: URL(fileURLWithPath: top, isDirectory: true),
                                                       includingPropertiesForKeys: keys,
                                                       options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            while let url = walker.nextObject() as? URL {
                if Task.isCancelled { return }
                if CueFolders.isSheet(url) { cues.append(url.standardizedFileURL); continue }
                guard AudioFiles.isAudio(url) else {
                    if !known.isEmpty, (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                        let key = url.standardizedFileURL.path.pathKey
                        if known.contains(key) {
                            walker.skipDescendants()
                            skipped.insert(key)
                            addChain(url.standardizedFileURL.path)
                        }
                    }
                    continue
                }
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isDirectory != true else { continue }
                let path = url.standardizedFileURL.path
                addChain(parent(path))
                files.append((URL(fileURLWithPath: path), v.contentModificationDate?.timeIntervalSince1970 ?? 0, Int64(v.fileSize ?? 0)))
            }
        }
        if !skipped.isEmpty {
            existing = existing.filter { !isUnder($0.key, skipped, top: topKey) }
        }
        let sheets = CueFolders.sheets(cues)
        let hidden = Set(sheets.flatMap { $0.splitFiles.map(\.path.pathKey) })
        for t in sheets.flatMap(CueFolders.trackURLs) {
            if let s = MetadataReader.cueStamp(t) { files.append((t, s.mtime, s.size)) }
        }
        for (url, mtime, size) in files where !hidden.contains(url.path.pathKey) {
            if let old = existing.removeValue(forKey: url.path.pathKey), old.0 == mtime, old.1 == size { continue }
            if isDownloaded(url) {
                changed.append(url)
            } else if let m = shared?.lookup(url, mtime: mtime, size: size) {
                received.append(m)
            }
        }
        store.upsert(received)
        store.delete(paths: Array(existing.keys))
        if skipKnown {
            let found = Set(folders.map(\.pathKey))
            let stale = known.filter { !found.contains($0) && !skipped.contains($0) && !isUnder($0, skipped, top: topKey) }
            store.updateFolders(root: rootPath, removing: Array(stale), adding: folders.sorted())
        } else {
            store.replaceFolders(root: rootPath, folders: folders.sorted())
        }

        let total = changed.count
        guard total > 0 else { return }
        var processed = 0
        var batch: [TrackMetadata] = []
        await withTaskGroup(of: TrackMetadata?.self) { group in
            var iterator = changed.makeIterator()
            for _ in 0..<6 {
                guard let u = iterator.next() else { break }
                group.addTask { await MetadataReader.read(u) }
            }
            for await result in group {
                if Task.isCancelled { group.cancelAll(); break }
                processed += 1
                if let m = result { batch.append(m) }
                if batch.count >= 200 {
                    store.upsert(batch)
                    batch.removeAll(keepingCapacity: true)
                    let p = ScanProgress(running: true, processed: processed, total: total)
                    await MainActor.run { progress?(p) }
                }
                if let u = iterator.next() { group.addTask { await MetadataReader.read(u) } }
            }
        }
        store.upsert(batch)
    }
}

#if os(macOS)
/// FSEvents on library roots, debounced; reports the changed directories, and whether events were lost
/// (or a root moved) so that only a full rescan is reliable.
public final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let handler: ([String], Bool) -> Void
    private var pendingPaths = Set<String>()
    private var pendingFull = false
    private var debounce: DispatchWorkItem?

    private static let lossFlags = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
        | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)

    public init(handler: @escaping ([String], Bool) -> Void) {
        self.handler = handler
    }

    deinit { stop() }

    public func watch(_ paths: [String]) {
        stop()
        guard !paths.isEmpty else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let me = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let arr = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let lost = (0..<count).contains { flags[$0] & FolderWatcher.lossFlags != 0 }
            me.received(Array(arr.prefix(count)), lost: lost)
        }
        stream = FSEventStreamCreate(nil, callback, &ctx, paths as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                     UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagIgnoreSelf
                                         | kFSEventStreamCreateFlagWatchRoot))
        if let s = stream {
            FSEventStreamSetDispatchQueue(s, DispatchQueue.main)
            FSEventStreamStart(s)
        }
    }

    public func stop() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            stream = nil
        }
    }

    private func received(_ paths: [String], lost: Bool) {
        pendingPaths.formUnion(paths.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 })
        pendingFull = pendingFull || lost
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let p = Array(self.pendingPaths)
            let full = self.pendingFull
            self.pendingPaths.removeAll()
            self.pendingFull = false
            self.handler(p, full)
        }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }
}
#else
/// iOS has no FSEvents; folders are rescanned on demand instead.
public final class FolderWatcher {
    public init(handler: @escaping ([String], Bool) -> Void) {}
    public func watch(_ paths: [String]) {}
    public func stop() {}
}
#endif
