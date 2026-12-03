// swift-tools-version: 6.0
import PackageDescription

// Read-only diagnosis of Kveikur's device sync folder; never part of the app.
let package = Package(
    name: "kveikur-sync-doctor",
    platforms: [.macOS(.v15)],
    targets: [
        // Symlink to the app's core sources, so the tool doesn't depend on the checkout's folder name.
        .target(name: "KveikurCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "SyncDoctor", dependencies: ["KveikurCore"]),
        .executableTarget(name: "kveikur-sync-doctor", dependencies: ["SyncDoctor"]),
        .testTarget(name: "SyncDoctorTests", dependencies: ["SyncDoctor", "KveikurCore"]),
    ],
    swiftLanguageModes: [.v5]
)
