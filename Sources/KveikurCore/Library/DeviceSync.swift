import Combine
import Foundation

/// One "Sync with other devices" switch for queue handoff and shared state. Both live in one small folder
/// (`queue/` and `state/` inside it); the music folders on each device can differ. On the Mac the folder
/// defaults to iCloud Drive/Kveikur; iOS only grants access to a folder the user picked once.
@MainActor
public final class DeviceSync: ObservableObject {
    @Published public private(set) var enabled: Bool
    @Published public private(set) var folder: URL?
    @Published public private(set) var status = ""

    public let handoff: HandoffController
    public let sharedState: SharedStateController
    private let defaults: UserDefaults
    private var access: URL?
    private var bag: Set<AnyCancellable> = []

    private static let enabledKey = "syncEnabled", bookmarkKey = "syncBookmark", pathKey = "syncPath"

    public init(handoff: HandoffController, sharedState: SharedStateController, defaults: UserDefaults = .standard) {
        self.handoff = handoff
        self.sharedState = sharedState
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.enabledKey)
        handoff.objectWillChange.merge(with: sharedState.objectWillChange)
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &bag)
        if enabled { restore() }
    }

    /// iCloud Drive/Kveikur when iCloud Drive is on and reachable without asking (the Mac app is not sandboxed).
    nonisolated public static var defaultFolder: URL? {
        #if os(macOS)
        let drive = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        guard FileManager.default.fileExists(atPath: drive.path) else { return nil }
        return drive.appendingPathComponent("Kveikur", isDirectory: true)
        #else
        return nil
        #endif
    }

    /// Turns sync on with `url`, the folder used last time, or the default one. False when a folder has to be picked.
    @discardableResult
    public func enable(folder url: URL? = nil) -> Bool {
        guard let url = url ?? storedFolder() ?? Self.defaultFolder else {
            status = "Choose the Kveikur folder in iCloud Drive"
            return false
        }
        stopAccess()
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            status = "Kveikur could not use that folder"
            return false
        }
        if scoped { access = url }
        if let bookmark = try? url.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(bookmark, forKey: Self.bookmarkKey)
        } else {
            defaults.removeObject(forKey: Self.bookmarkKey)
        }
        defaults.set(url.path, forKey: Self.pathKey)
        defaults.set(true, forKey: Self.enabledKey)
        enabled = true
        connect(url)
        return true
    }

    public func disable() {
        defaults.set(false, forKey: Self.enabledKey)
        enabled = false
        status = ""
        connect(nil)
        stopAccess()
    }

    private func restore() {
        guard let url = storedFolder() ?? Self.defaultFolder else {
            status = "Choose the Kveikur folder in iCloud Drive again"
            return
        }
        if url.startAccessingSecurityScopedResource() { access = url }
        connect(url)
    }

    /// The folder picked last time, from its bookmark (iOS) or path (Mac).
    private func storedFolder() -> URL? {
        var stale = false
        if let data = defaults.data(forKey: Self.bookmarkKey),
           let url = try? URL(resolvingBookmarkData: data, options: Self.resolveOptions, relativeTo: nil, bookmarkDataIsStale: &stale) {
            if stale, let fresh = try? url.bookmarkData(options: Self.bookmarkOptions, includingResourceValuesForKeys: nil, relativeTo: nil) {
                defaults.set(fresh, forKey: Self.bookmarkKey)
            }
            return url
        }
        guard let path = defaults.string(forKey: Self.pathKey), FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func connect(_ url: URL?) {
        folder = url
        if url != nil { status = "" }
        handoff.setFolder(url?.appendingPathComponent("queue", isDirectory: true))
        sharedState.setFolder(url?.appendingPathComponent("state", isDirectory: true))
    }

    private func stopAccess() {
        access?.stopAccessingSecurityScopedResource()
        access = nil
    }

    #if os(macOS)
    private static let bookmarkOptions: URL.BookmarkCreationOptions = .withSecurityScope
    private static let resolveOptions: URL.BookmarkResolutionOptions = .withSecurityScope
    #else
    private static let bookmarkOptions: URL.BookmarkCreationOptions = []
    private static let resolveOptions: URL.BookmarkResolutionOptions = []
    #endif
}
