import Foundation

/// Small files in a folder that other devices sync (iCloud Drive and the like). Reads never block on the network:
/// a file that is not downloaded yet reads as missing and is requested, and the next read picks it up.
public enum SharedFolder {
    /// File names in `folder`, with iCloud placeholders (`.name.icloud`) reported under their real names.
    public static func names(in folder: URL) -> [String] {
        let raw = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return raw.map { name in
            guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return name }
            return String(name.dropFirst().dropLast(".icloud".count))
        }
    }

    public static func read(_ url: URL) -> Data? {
        guard isLocal(url) else { return nil }
        var data: Data?
        var error: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { data = try? Data(contentsOf: $0) }
        return data
    }

    /// Like `read`, but gives a file that has to be downloaded first up to `timeout` to arrive.
    public static func read(_ url: URL, waiting timeout: Duration) async -> Data? {
        let deadline = ContinuousClock.now + timeout
        while true {
            if let data = read(url) { return data }
            guard modified(url) != nil, !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    public static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordination: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordination) { target in
            do { try data.write(to: target, options: .atomic) } catch { failure = error }
        }
        if let error = coordination ?? failure { throw error }
    }

    /// Modification date, or nil when the file is absent; a cheap check before reading.
    public static func modified(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private static func isLocal(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            let placeholder = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
            if fm.fileExists(atPath: placeholder.path) { try? fm.startDownloadingUbiquitousItem(at: url) }
            return false
        }
        guard let v = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
              v.isUbiquitousItem == true, let status = v.ubiquitousItemDownloadingStatus else { return true }
        if status == .current { return true }
        try? fm.startDownloadingUbiquitousItem(at: url)
        return status == .downloaded
    }
}
