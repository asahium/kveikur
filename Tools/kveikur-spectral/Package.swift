// swift-tools-version: 6.0
import PackageDescription

// Spectral checks of the library; never part of the app.
let package = Package(
    name: "kveikur-spectral",
    platforms: [.macOS(.v15)],
    targets: [
        // Symlink to the app's core sources, so the tool doesn't depend on the checkout's folder name.
        .target(name: "KveikurCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "SpectralKit", dependencies: ["KveikurCore"]),
        .executableTarget(name: "kveikur-spectral", dependencies: ["SpectralKit", "KveikurCore"]),
        .testTarget(name: "SpectralKitTests", dependencies: ["SpectralKit", "KveikurCore"]),
    ],
    swiftLanguageModes: [.v5]
)
