{
  description = "org-tasksync development shell (Emacs tests, TaskSyncCore on Linux)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in {
      # nix develop -c swift test --package-path ios/TaskSyncCore
      # nix develop -c emacs --batch -Q -L emacs -L emacs/test -l emacs/test/org-tasksync-test.el -f ert-run-tests-batch-and-exit
      devShells = forAll (pkgs: {
        default = pkgs.mkShell.override { stdenv = pkgs.swiftPackages.stdenv; } {
          packages = [
            pkgs.swift
            pkgs.swiftpm
            pkgs.emacs-nox
            pkgs.git
          ];
        };
      });
    };
}
