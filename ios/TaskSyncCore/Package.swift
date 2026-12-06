// swift-tools-version:5.9
import PackageDescription

// The nix Swift toolchain on macOS has neither XCTest's runner nor Swift
// Testing (see ../README.md), so the tests are an executable that uses the
// XCTest library through XCTMain. Run them with `swift run TaskSyncCoreTests`.
let package = Package(
    name: "TaskSyncCore",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "TaskSyncCore", targets: ["TaskSyncCore"]),
        .library(name: "TaskSyncGit", targets: ["TaskSyncGit"]),
    ],
    targets: [
        // The app logic; it needs no libgit2, so it builds for iOS.
        .target(name: "TaskSyncCore"),
        // libgit2 for GitStore: from nixpkgs through the flake on macOS (its
        // shell sets CPATH and LIBRARY_PATH); the iOS build comes with the
        // Xcode phase.
        .systemLibrary(name: "CLibgit2"),
        .target(name: "TaskSyncGit", dependencies: ["TaskSyncCore", "CLibgit2"]),
        .executableTarget(
            name: "TaskSyncCoreTests",
            dependencies: ["TaskSyncCore", "TaskSyncGit", "CLibgit2"],
            path: "Tests/TaskSyncCoreTests"
        ),
    ]
)
