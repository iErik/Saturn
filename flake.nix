{
  description = "Saturn: compositor-agnostic Wayland desktop shell, saturnctl daemon, and Pinboard";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    pleamar = {
      url = "github:k4ditano/pleamar";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      pleamar,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);

      mkPackages =
        system: pkgs:
        let
          pleamarPkg = pleamar.packages.${system}.pleamar;

          saturnctl = pkgs.callPackage ./nix/packages/saturnctl.nix {
            src = ./saturnctl;
          };

          pinboard = pkgs.callPackage ./nix/packages/pinboard.nix {
            pleamar = pleamarPkg;
            pinboardSrc = ./apps/pinboard;
            rimLightShader = ./shells/pleamar/shaders/rim_light.wgsl;
            commonScrollbar = ./shells/pleamar/common/scrollbar.plm;
            commonGlassSurface = ./shells/pleamar/common/glass_surface.plm;
          };

          saturn-shell = pkgs.callPackage ./nix/packages/saturn-shell.nix {
            pleamar = pleamarPkg;
            inherit saturnctl pinboard;
            src = ./shells/pleamar;
          };
        in
        {
          default = saturn-shell;
          inherit
            saturn-shell
            saturnctl
            pinboard
            ;
          pleamar = pleamarPkg;
        };
    in
    {
      packages = forAllSystems (system: mkPackages system nixpkgs.legacyPackages.${system});

      apps = forAllSystems (
        system:
        let
          p = self.packages.${system};
        in
        {
          default = {
            type = "app";
            program = "${p.saturn-shell}/bin/saturn-shell";
            meta.description = "Launch Saturn's Pleamar Desktop Shell";
          };
          saturn-shell = {
            type = "app";
            program = "${p.saturn-shell}/bin/saturn-shell";
            meta.description = "Launch Saturn's Pleamar Desktop Shell";
          };
          saturnctl = {
            type = "app";
            program = "${p.saturnctl}/bin/saturnctl";
            meta.description = "Run the saturnctl compositor control daemon and CLI";
          };
          pinboard = {
            type = "app";
            program = "${p.pinboard}/bin/pinboard";
            meta.description = "Launch Pinboard reference image and video board";
          };
          pleamar = {
            type = "app";
            program = "${p.pleamar}/bin/pleamar";
            meta.description = "Run the Pleamar scene runtime";
          };
        }
      );

      overlays.default = final: _prev:
        let
          p = mkPackages final.stdenv.hostPlatform.system final;
        in
        {
          inherit (p)
            saturn-shell
            saturnctl
            pinboard
            pleamar
            ;
        };

      homeManagerModules = rec {
        saturn = import ./nix/home-manager.nix self;
        default = saturn;
      };

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          p = self.packages.${system};
        in
        {
          # The wrappers' own tools, so `./run` works like the installed
          # Shell, plus what building saturnctl needs.
          default = pkgs.mkShell {
            packages =
              [
                pkgs.odin
                pkgs.gnumake
              ]
              ++ p.saturn-shell.runtimeTools
              ++ p.pinboard.runtimeTools;

            # The Shell's fonts (Noto Color Emoji), as its wrappers set them.
            FONTCONFIG_FILE = p.saturn-shell.fontsConf;

            # A saturnctl built in this checkout comes before an installed one.
            shellHook = ''
              if root=$(git rev-parse --show-toplevel 2>/dev/null); then
                export PATH="$root/saturnctl/build:$PATH"
              fi
            '';
          };
        }
      );
    };
}
