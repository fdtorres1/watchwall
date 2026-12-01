// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WatchWall",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "WatchWallProtocol",
            targets: ["WatchWallProtocol"]
        ),
        .library(
            name: "WatchWallClient",
            targets: ["WatchWallClient"]
        ),
        .library(
            name: "WatchWallVideo",
            targets: ["WatchWallVideo"]
        ),
        .executable(
            name: "WatchWallApp",
            targets: ["WatchWallApp"]
        ),
    ],
    targets: [
        .target(
            name: "WatchWallProtocol"
        ),
        .target(
            name: "WatchWallClient",
            dependencies: ["WatchWallProtocol"]
        ),
        .target(
            name: "WatchWallVideo",
            dependencies: ["WatchWallProtocol"]
        ),
        .target(
            name: "WatchWallAppCore",
            dependencies: ["WatchWallProtocol", "WatchWallClient", "WatchWallVideo"]
        ),
        .executableTarget(
            name: "WatchWallApp",
            dependencies: ["WatchWallAppCore"]
        ),
        .testTarget(
            name: "WatchWallProtocolTests",
            dependencies: ["WatchWallProtocol"]
        ),
        .testTarget(
            name: "WatchWallClientTests",
            dependencies: ["WatchWallClient", "WatchWallProtocol"]
        ),
        .testTarget(
            name: "WatchWallVideoTests",
            dependencies: ["WatchWallVideo", "WatchWallProtocol"]
        ),
        .testTarget(
            name: "WatchWallAppTests",
            dependencies: ["WatchWallAppCore", "WatchWallClient", "WatchWallProtocol", "WatchWallVideo"]
        ),
    ]
)
