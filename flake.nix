{
  description = "straps-divergent — fork a Straps session's transcript into a parallel session";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    straps = {
      url = "github:ducharmemp/straps";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    neovim-nightly-overlay.url = "github:nix-community/neovim-nightly-overlay";
  };

  outputs = { self, nixpkgs, straps, ... }@inputs:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      nightlyPackages = system: inputs.neovim-nightly-overlay.inputs.nixpkgs.legacyPackages.${system}.extend (_: _: {
        neovim-unwrapped = inputs.neovim-nightly-overlay.packages.${system}.default;
      });

      mkPlugin = pkgs: pkgs.vimUtils.buildVimPlugin {
        pname = "straps-divergent";
        version = self.shortRev or self.dirtyShortRev or "dev";
        src = self;
        dependencies = [ straps.packages.${pkgs.stdenv.hostPlatform.system}.default ];
        meta = {
          description = "Fork a Straps session's transcript into a parallel session";
          license = nixpkgs.lib.licenses.mit;
        };
      };

      mkTrynix = pkgs: pkgs.wrapNeovimUnstable pkgs.neovim-unwrapped {
        plugins = [ straps.packages.${pkgs.stdenv.hostPlatform.system}.default (mkPlugin pkgs) ];
        waylandSupport = false;
        luaRcContent = ''require("straps").setup({}) require("straps-divergent").setup({})'';
        wrapperArgs = [ "--prefix" "PATH" ":" (nixpkgs.lib.makeBinPath [ pkgs.curl pkgs.ripgrep ]) ];
      };
    in
    {
      packages = forAllSystems (pkgs: rec {
        straps-divergent = mkPlugin pkgs;
        trynix = mkTrynix pkgs;
        default = straps-divergent;
      });

      overlays.default = final: prev: {
        vimPlugins = prev.vimPlugins // { straps-divergent = mkPlugin final; };
      };

      nixvimModules = rec {
        straps-divergent = { lib, config, pkgs, ... }:
          let
            cfg = config.plugins.straps-divergent;
          in
          {
            options.plugins.straps-divergent = {
              enable = lib.mkEnableOption "straps-divergent, the Straps session fork tool";
              package = lib.mkOption {
                type = lib.types.package;
                default = mkPlugin pkgs;
                defaultText = lib.literalExpression ''straps-divergent.packages.''${system}.default'';
                description = "The straps-divergent plugin package.";
              };
            };
            config = lib.mkIf cfg.enable {
              extraPlugins = [ cfg.package ];
              extraConfigLua = lib.mkAfter ''
                require("straps-divergent").setup()
              '';
            };
          };
        default = straps-divergent;
      };

      checks = nixpkgs.lib.genAttrs systems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          mkTests = pkgs: pkgs.stdenvNoCC.mkDerivation {
            name = "straps-divergent-tests";
            src = self;
            nativeBuildInputs = [
              pkgs.neovim pkgs.git pkgs.curl
              pkgs.luajitPackages.busted pkgs.luajitPackages.nlua
            ];
            dontBuild = true;
            doCheck = true;
            checkPhase = ''
              export HOME=$TMPDIR
              export XDG_DATA_HOME=$TMPDIR/data XDG_STATE_HOME=$TMPDIR/state XDG_CACHE_HOME=$TMPDIR/cache
              export STRAPS_ROOT=${straps}
              fail=0
              for t in tests/*_spec.lua; do
                echo "== $t"
                busted "$t" || fail=1
              done
              [ "$fail" = 0 ]
            '';
            installPhase = "touch $out";
          };
        in
        {
          tests = mkTests pkgs;
        }
        // nixpkgs.lib.optionalAttrs (inputs.neovim-nightly-overlay.packages ? ${system}) {
          tests-nightly = mkTests (nightlyPackages system);
        });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.neovim pkgs.curl
            pkgs.luajitPackages.busted pkgs.luajitPackages.nlua
          ];
          STRAPS_ROOT = "${straps}";
        };
      });
    };
}
