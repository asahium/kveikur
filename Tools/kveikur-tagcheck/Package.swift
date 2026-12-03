// swift-tools-version: 6.0
import PackageDescription

// Library lint over Kveikur's index; report only, never part of the app.
let package = Package(
    name: "kveikur-tagcheck",
    platforms: [.macOS(.v15)],
    targets: [
        // Symlink to the app's core sources, so the tool doesn't depend on the checkout's folder name.
        .target(name: "KveikurCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "TagCheckKit", dependencies: ["KveikurCore"], linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "kveikur-tagcheck", dependencies: ["TagCheckKit"]),
        .testTarget(name: "TagCheckKitTests", dependencies: ["TagCheckKit"]),
    ],
    swiftLanguageModes: [.v5]
)
