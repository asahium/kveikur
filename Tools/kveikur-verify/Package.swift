// swift-tools-version: 6.0
import PackageDescription

// Library integrity checks; report only, never part of the app.
let package = Package(
    name: "kveikur-verify",
    platforms: [.macOS(.v15)],
    targets: [
        // Symlink to the app's core sources, so the tool doesn't depend on the checkout's folder name.
        .target(name: "KveikurCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "VerifyKit", dependencies: ["KveikurCore"]),
        .executableTarget(name: "kveikur-verify", dependencies: ["VerifyKit"]),
        .testTarget(name: "VerifyKitTests", dependencies: ["VerifyKit"]),
    ],
    swiftLanguageModes: [.v5]
)
