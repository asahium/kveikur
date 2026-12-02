// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "kveikurctl",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "KveikurCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "kveikurctl", dependencies: ["KveikurCore"]),
    ],
    swiftLanguageModes: [.v5]
)
