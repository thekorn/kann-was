{
  description = "kann-was: a design tool built with Zig and NanoUI";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { self, nixpkgs }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
    in
    {
      # `nix run` starts the editor; `nix build` puts it in ./result.
      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = self.packages.${system}.kann-was;
          kann-was = pkgs.callPackage ./nix/package.nix { zig = import ./nix/zig.nix pkgs; };
          # `just coverage` builds this on first use, so the devenv shell
          # does not pay for it.
          zig-cov = pkgs.callPackage ./nix/zig-cov.nix { zig = import ./nix/zig.nix pkgs; };
        }
      );
    };
}
