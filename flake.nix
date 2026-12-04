{
  description = "Compose Git revisions and serve the resulting source archives over HTTP";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  inputs.home-manager = {
    url = "github:nix-community/home-manager/release-26.05";
    inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { self, nixpkgs, home-manager }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      each = nixpkgs.lib.genAttrs systems;
      backendFor = pkgs:
        let hs = pkgs.haskellPackages;
        in hs.mkDerivation {
          pname = "treeweave";
          version = "0.1.0.0";
          src = ./backend;
          isLibrary = false;
          isExecutable = true;
          executableHaskellDepends = with hs; [
            base aeson bytestring containers cryptohash-sha256 directory filelock filepath
            http-types optparse-applicative process temporary text unix wai warp
            http-media servant servant-server commonmark lens servant-docs
          ];
          license = [ ];
        };
    in {
      packages = each (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          backend = backendFor pkgs;
        in {
          default = pkgs.runCommand "treeweave" {
            nativeBuildInputs = [ pkgs.makeWrapper ];
            meta.mainProgram = "treeweave";
          } ''
            mkdir -p $out/bin
            makeWrapper ${backend}/bin/treeweave $out/bin/treeweave \
              --prefix PATH : ${pkgs.lib.makeBinPath [ pkgs.gitMinimal pkgs.curl pkgs.gzip ]}
            ln -s treeweave $out/bin/flake-compose
          '';
        });
      devShells = each (system:
        let pkgs = nixpkgs.legacyPackages.${system};
        in {
          default = pkgs.mkShell {
            inputsFrom = [ (backendFor pkgs).env ];
            packages = with pkgs; [
              cabal-install gitMinimal curl gzip python3 overmind tmux
            ];
          };
        });
      nixosModules.default = import ./nix/nixos-module.nix self;
      homeModules.default = import ./nix/home-module.nix self;
      apps = each (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/treeweave";
          meta.description = "Start the loopback Git composition daemon";
        };
      });
      checks = each (system:
        let pkgs = nixpkgs.legacyPackages.${system};
        in {
          integration = pkgs.runCommand "treeweave-integration" {
            nativeBuildInputs = [ self.packages.${system}.default pkgs.python3 pkgs.git ];
          } ''
            export HOME="$TMPDIR/home"
            mkdir -p "$HOME"
            python3 ${./test/integration.py}
            touch "$out"
          '';
        } // nixpkgs.lib.optionalAttrs pkgs.stdenv.isLinux {
          nixos-module = import ./nix/tests/nixos.nix { inherit pkgs self; };
          home-manager-module = import ./nix/tests/home-manager.nix { inherit pkgs self home-manager; };
        });
    };
}
