{
  description = "Experimental CachyOS and OGC signed EAC Linux v2 boot paths for NixOS";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      vendor = import ./packages { inherit pkgs; inherit (pkgs) lib; };
      ogc = import ./packages/ogc.nix { inherit pkgs; inherit (pkgs) lib; };
    in {
      nixosModules.default = import ./modules;
      nixosModules.update = import ./modules/update.nix;
      packages.${system} = {
        inherit (vendor) ca kernel boot nvidiaModules espTool;
        eac-clean = vendor.eacClean;
        ogc-ca = ogc.ca;
        ogc-kernel = ogc.kernel;
        ogc-boot = ogc.boot;
        ogc-extraModules = ogc.extraModules;
        ogc-nvidiaModules = ogc.nvidiaModules;
        ogc-espTool = ogc.espTool;
        ogc-enroll-mok = ogc.enrollMok;
        default = vendor.kernel;
      };
      checks.${system} = import ./tests { inherit pkgs nixpkgs vendor ogc; };
      devShells.${system}.update = pkgs.mkShellNoCC {
        packages = with pkgs; [
          cpio
          curl
          gnupg
          gnutar
          gzip
          kmod
          libarchive
          openssl
          python3
          rpm
          sbsigntool
          xz
          zstd
        ];
      };
    };
}
