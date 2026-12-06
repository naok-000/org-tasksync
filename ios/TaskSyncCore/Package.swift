// swift-tools-version:5.9
import PackageDescription

// The nix Swift toolchain on macOS has neither XCTest's runner nor Swift
// Testing (see ../README.md), so the tests are an executable that uses the
// XCTest library through XCTMain. Run them with `swift run TaskSyncCoreTests`.
let package = Package(
    name: "TaskSyncCore",
    products: [.library(name: "TaskSyncCore", targets: ["TaskSyncCore"])],
    targets: [
        .target(name: "TaskSyncCore"),
        .executableTarget(
            name: "TaskSyncCoreTests",
            dependencies: ["TaskSyncCore"],
            path: "Tests/TaskSyncCoreTests"
        ),
    ]
)
