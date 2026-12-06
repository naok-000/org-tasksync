# iOS side

`TaskSyncCore/` is a Swift package with the core rules of `docs/DESIGN.md` sections 2 to 4, the same ones `emacs/` implements: the field registry, events (parsed and validated once from a JSON line, written back with the keys in order), and picking the value to show with its conflicts. It does not depend on UIKit or SwiftUI, and it is checked against the shared vectors in `spec/vectors/`, read from the repository.

The app itself, with its screens and the git store, is not here yet and will need Xcode.

## Run the tests

The tests run on the Mac mini with no Xcode, from the flake's `aarch64-darwin` shell. From any machine that can `ssh naotaro-lab-macmini`:

```sh
scripts/test-swift.sh
```

It copies the repository to `~/org-tasksync-build/` on the Mac mini, runs the tests there with `nix develop`, and exits non-zero if the build or a test fails.

On a Mac where the flake's shell is available, run them directly:

```sh
cd ios/TaskSyncCore && nix develop ../.. -c swift run TaskSyncCoreTests
```

The tests are an executable that calls `XCTMain`, not a `swift test` target, because the nix toolchain cannot run either test framework on macOS 15: `swift test` stops with "XCTest not available; download and install Xcode", and Swift Testing's macro plugin in nixpkgs is built for macOS 26 and does not load. With Xcode, the same test files can move to a regular `.testTarget`.
