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
      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.emacs-nox
            pkgs.git
            pkgs.prettier
            pkgs.tlaplus
            pkgs.tmux
          ];
        };
      });
    };
}
