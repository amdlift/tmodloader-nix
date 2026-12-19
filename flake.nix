{
  description = "tModLoader dedicated server package and multi-instance NixOS module";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      overlays.default = final: _prev: {
        tmodloader-server = final.callPackage ./package.nix { };
      };

      packages = forAllSystems (pkgs: rec {
        tmodloader-server = pkgs.callPackage ./package.nix { };
        default = tmodloader-server;
      });

      nixosModules.default = {
        imports = [ ./tmodloader.nix ];
        nixpkgs.overlays = [ self.overlays.default ];
      };
      nixosModules.tmodloader = self.nixosModules.default;

      checks = forAllSystems (pkgs: {
        multi-server = pkgs.callPackage ./test.nix { };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
