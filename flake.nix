{
  description = "org-tasksync: sync Emacs org TODOs with iPhone";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (s: f nixpkgs.legacyPackages.${s});
    in
    {
      devShells = forAll (
        pkgs:
        if pkgs.stdenv.hostPlatform.isDarwin then
          {
            # No Xcode here: only what swift build and swift test need.
            default = pkgs.mkShell {
              packages = [
                pkgs.swift
                pkgs.swiftpm
                pkgs.git
                pkgs.prettier
              ];
              # SwiftPM's system library target (ios/TaskSyncCore/Sources/CLibgit2)
              # finds the header through CPATH; the linker needs
              # `swift run -Xlinker -L$LIBGIT2_LIB`.
              shellHook = ''
                export CPATH=${pkgs.libgit2.dev}/include''${CPATH:+:$CPATH}
                export LIBGIT2_LIB=${pkgs.libgit2.lib}/lib
              '';
            };
          }
        else
          {
            default = pkgs.mkShell {
              packages = [
                pkgs.emacs-nox
                pkgs.git
                pkgs.prettier
                pkgs.tlaplus
                pkgs.tmux
              ];
            };
            # The Swift core's tests, on Linux (scripts/test-swift.sh). Kept
            # out of the default shell so the Emacs and model checks do not
            # download the Swift toolchain. Swift's own stdenv lets SwiftPM
            # find the toolchain's runtime libraries (libdispatch, Foundation).
            swift = pkgs.mkShell.override { stdenv = pkgs.swift.stdenv; } {
              packages = [
                pkgs.swift
                pkgs.swiftpm
                pkgs.git
                pkgs.libgit2
              ];
              # On Linux the Swift compiler does not read CPATH for the
              # CLibgit2 module, so scripts/test-swift.sh passes the header
              # directory with -Xcc -I.
              shellHook = ''
                export LIBGIT2_INCLUDE=${pkgs.libgit2.dev}/include
                export LIBGIT2_LIB=${pkgs.libgit2.lib}/lib
              '';
            };
          }
      );

      # cmake and xcodegen for the iOS app, at the versions flake.lock pins:
      # `nix shell .#ios-tools`. Not a dev shell, because the darwin dev shell
      # points DEVELOPER_DIR and SDKROOT at nix's macOS SDK, which has no iOS
      # SDK. xcodegen finds its setting presets in ../share/xcodegen next to
      # the bin folder it runs from, and buildEnv links both.
      packages.aarch64-darwin.ios-tools =
        let
          pkgs = nixpkgs.legacyPackages.aarch64-darwin;
        in
        pkgs.buildEnv {
          name = "ios-tools";
          paths = [
            pkgs.cmake
            pkgs.xcodegen
          ];
        };
    };
}
