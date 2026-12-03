import Foundation
import KveikurCore

/// The app's sync settings, read from its defaults domain. Only reads: the preferences are never written.
public struct SyncSettings {
    public var enabled: Bool?
    public var folder: URL?
    public var source: String

    /// Same order as the app: the bookmark, then the stored path if it exists, then the iCloud Drive default.
    public static func read(domain: String = "dev.kveikur.player") -> SyncSettings {
        guard let defaults = UserDefaults(suiteName: domain), defaults.persistentDomain(forName: domain) != nil else {
            return SyncSettings(enabled: nil, folder: DeviceSync.defaultFolder, source: "iCloud Drive default; no preferences found")
        }
        let enabled = defaults.bool(forKey: "syncEnabled")
        var stale = false
        if let data = defaults.data(forKey: "syncBookmark"),
           let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) {
            return SyncSettings(enabled: enabled, folder: url, source: "bookmark in preferences")
        }
        if let path = defaults.string(forKey: "syncPath"), FileManager.default.fileExists(atPath: path) {
            return SyncSettings(enabled: enabled, folder: URL(fileURLWithPath: path, isDirectory: true), source: "syncPath in preferences")
        }
        return SyncSettings(enabled: enabled, folder: DeviceSync.defaultFolder, source: "iCloud Drive default")
    }
}
