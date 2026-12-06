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
