// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "HapticBuddy",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "HapticBuddy", path: "Sources/HapticBuddy")
    ]
)
