import Foundation

/// iCloud Drive files may be listed without their contents being on this device. Opening such a file downloads it
/// and blocks until it is there, so anything that reads files the user did not ask to play checks here first.
public enum CloudFile {
    /// For cue tracks, whether the image is. Files that can't be examined count as downloaded: reading them fails fast.
    public static func isDownloaded(_ url: URL) -> Bool {
        var info = stat()
        guard stat(CueTrackRef.audioFile(url).path, &info) == 0 else { return true }
        return info.st_flags & UInt32(SF_DATALESS) == 0
    }

    /// Whether the file or folder is kept in iCloud, downloaded or not.
    public static func isInCloud(_ url: URL) -> Bool {
        (try? CueTrackRef.audioFile(url).resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }

    /// Audio files below `folder`: how many there are and how many are on this device. Nil when cancelled.
    public static func count(in folder: URL) -> (total: Int, downloaded: Int)? {
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil,
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return (0, 0) }
        var total = 0, downloaded = 0
        while let u = walker.nextObject() as? URL {
            if Task.isCancelled { return nil }
            guard AudioFiles.isAudio(u) else { continue }
            total += 1
            if isDownloaded(u) { downloaded += 1 }
        }
        return (total, downloaded)
    }

    /// The files among `tracks` that are only in iCloud, and their size. Cue tracks stand for their image.
    public static func missing(_ tracks: [URL]) -> (files: [URL], bytes: Int64) {
        let files = Set(tracks.map(CueTrackRef.audioFile)).filter { !isDownloaded($0) }.sorted { $0.path < $1.path }
        return (files, files.reduce(0) { $0 + size($1) })
    }

    /// Starts downloads; they finish in the background. Returns the error of the first file that could not be requested.
    public static func download(_ files: [URL]) -> (started: [URL], error: Error?) {
        var started: [URL] = []
        var failure: Error?
        for f in files {
            do {
                try FileManager.default.startDownloadingUbiquitousItem(at: f)
                started.append(f)
            } catch {
                failure = failure ?? error
            }
        }
        return (started, failure)
    }

    public struct Eviction {
        public var removed = 0
        public var bytes: Int64 = 0
        /// Not uploaded yet, so this device has the only copy.
        public var notUploaded = 0
        public var inUse = 0
        public var failed = 0
        public var error: Error?
    }

    /// Removes local copies and keeps the files in iCloud. Files outside iCloud are never touched.
    public static func evict(_ tracks: [URL], inUse: [URL] = []) -> Eviction {
        var out = Eviction()
        let used = Set(inUse.map { CueTrackRef.audioFile($0).path.pathKey })
        for f in Set(tracks.map(CueTrackRef.audioFile)) where isDownloaded(f) {
            guard let v = try? f.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsUploadedKey]),
                  v.isUbiquitousItem == true else { continue }
            if used.contains(f.path.pathKey) { out.inUse += 1; continue }
            guard v.ubiquitousItemIsUploaded == true else { out.notUploaded += 1; continue }
            let bytes = size(f)
            do {
                try FileManager.default.evictUbiquitousItem(at: f)
                out.removed += 1
                out.bytes += bytes
            } catch {
                out.failed += 1
                out.error = out.error ?? error
            }
        }
        return out
    }

    private static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }
}
