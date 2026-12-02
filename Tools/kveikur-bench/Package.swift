// swift-tools-version: 6.0
import PackageDescription

// Benchmarks and energy measurements; never part of the app.
let package = Package(
    name: "kveikur-bench",
    platforms: [.macOS(.v15)],
    targets: [
        // Symlink to the app's core sources, so the tool doesn't depend on the checkout's folder name.
        .target(name: "KveikurCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "kveikur-bench", dependencies: ["KveikurCore"]),
    ],
    swiftLanguageModes: [.v5]
)
