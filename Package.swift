// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Traffic",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "TrafficCore"),
        .executableTarget(name: "Traffic", dependencies: ["TrafficCore"]),
        .executableTarget(name: "traffic-log", dependencies: ["TrafficCore"]),
        .testTarget(name: "TrafficCoreTests", dependencies: ["TrafficCore"]),
    ]
)
