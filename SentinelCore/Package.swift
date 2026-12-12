// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SentinelCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "SentinelCore", targets: ["SentinelCore"]),
        .executable(name: "sentinel-replay", targets: ["sentinel-replay"]),
    ],
    targets: [
        .target(name: "SentinelCore"),
        .executableTarget(name: "sentinel-replay", dependencies: ["SentinelCore"]),
        .testTarget(name: "SentinelCoreTests", dependencies: ["SentinelCore"]),
    ]
)
