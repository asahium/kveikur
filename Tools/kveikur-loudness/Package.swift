// swift-tools-version: 6.0
import PackageDescription

// Loudness measurements for the library; never part of the app.
let package = Package(
    name: "kveikur-loudness",
    platforms: [.macOS(.v15)],
    targets: [
        // Symlink to the app's core sources, so the tool doesn't depend on the checkout's folder name.
        .target(name: "KveikurCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "LoudnessKit", dependencies: ["KveikurCore"]),
        .executableTarget(name: "kveikur-loudness", dependencies: ["LoudnessKit", "KveikurCore"]),
        .testTarget(name: "LoudnessKitTests", dependencies: ["LoudnessKit", "KveikurCore"]),
    ],
    swiftLanguageModes: [.v5]
)
