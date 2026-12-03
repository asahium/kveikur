import AppKit
import Foundation
import KveikurCore

/// Where the app keeps its data. The defaults come from the app's preferences (read only) and its usual folders.
public struct Locations {
    public var stateFolder: URL
    public var database: URL
    public var playlistsFolder: URL
    public var deviceID: String

    public init(stateFolder: URL, database: URL, playlistsFolder: URL, deviceID: String) {
        self.stateFolder = stateFolder
        self.database = database
        self.playlistsFolder = playlistsFolder
        self.deviceID = deviceID
    }

    public static let bundleID = "dev.kveikur.player"

    public static func app() -> Locations {
        let defaults = UserDefaults(suiteName: bundleID)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kveikur", isDirectory: true)
        return Locations(
            stateFolder: UserStateStore.defaultFolder(),
            database: support.appendingPathComponent("library.sqlite"),
            playlistsFolder: defaults?.string(forKey: "playlistsFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? PlaylistStore.defaultFolder(),
            deviceID: defaults?.string(forKey: "deviceID") ?? "kveikur-backup")
    }

    public static func kveikurIsRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }
}
