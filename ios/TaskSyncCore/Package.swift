// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TaskSyncCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "TaskSyncCore", targets: ["TaskSyncCore"]),
    ],
    targets: [
        .target(name: "TaskSyncCore"),
        .testTarget(name: "TaskSyncCoreTests", dependencies: ["TaskSyncCore"]),
    ]
)
