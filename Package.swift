// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "TagBar",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "TagCore"),
        .executableTarget(name: "TagBar", dependencies: ["TagCore"]),
        .testTarget(name: "TagCoreTests", dependencies: ["TagCore"]),
    ]
)
