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
          }
      );
    };
}
