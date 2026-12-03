// swift-tools-version: 6.0
import PackageDescription

// Export and import of likes, ratings, playlists and listening history; never part of the app.
let package = Package(
    name: "kveikur-backup",
    platforms: [.macOS(.v15)],
    targets: [
        // Symlink to the app's core sources, so the tool doesn't depend on the checkout's folder name.
        .target(name: "KveikurCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "BackupKit", dependencies: ["KveikurCore"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "kveikur-backup", dependencies: ["BackupKit"]),
        .testTarget(name: "BackupKitTests", dependencies: ["BackupKit", "KveikurCore"]),
    ],
    swiftLanguageModes: [.v5]
)
