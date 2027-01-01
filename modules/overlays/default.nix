{
  inputs,
  self,
  lib,
  ...
}:

let
  # Adapted from lisette2nix: emit Lisette to Go inside a Go module build.
  buildLisetteModule =
    pkgs:
    {
      src,
      vendorHash,
      lisette ? pkgs.lisette,
      passthru ? { },
      buildGoModule ? pkgs.buildGoModule,
      preEmit ? "",
      nativeBuildInputs ? [ ],
      postConfigure ? "",
      meta ? { },
      ...
    }@args:
    let
      inherit (fromTOML (builtins.readFile "${src}/lisette.toml")) project;
      emit = ''
        export HOME="$TMPDIR" GOWORK=off GOTOOLCHAIN=local
        rm -rf target
        ${preEmit}
        lis emit
        cd target
      '';
    in
    assert lib.assertMsg (vendorHash != null) "Lisette requires a vendorHash for the offline Go proxy";
    buildGoModule (
      {
        pname = project.name;
        inherit (project) version;
        subPackages = [ "." ];
      }
      // removeAttrs args [
        "lisette"
        "buildGoModule"
        "preEmit"
      ]
      // {
        passthru = passthru // {
          lisetteVendorPosition = builtins.unsafeGetAttrPos "vendorHash" args;
        };
        nativeBuildInputs = [ lisette ] ++ nativeBuildInputs;
        meta = {
          mainProgram = project.name;
        }
        // meta;
        proxyVendor = true;
        modBuildPhase = emit + /* sh */ ''
          go mod download
        '';
        postConfigure = emit + postConfigure;
      }
    );
in
{
  flake-file.inputs = {
    emacs-overlay.url = "gh:nix-community/emacs-overlay";
    opencode.url = "gh:anomalyco/opencode";
    lisette = {
      url = "gh:ivov/lisette";
      flake = false;
      tag = "lisette-v{version}";
    };
  };

  flake = {
    overlaid = {
      nixpkgs = {
        overlays = [
          inputs.emacs-overlay.overlay
          inputs.opencode.overlays.default
          self.overlays.lib
          self.overlays.lisette
          self.overlays.local
          self.overlays.default
          self.overlays.jailed
        ];

        config.allowUnfreePredicate =
          pkg:
          builtins.elem (lib.getName pkg) [
            "copilot-language-server"
            "replace" # 5/17/26: required by `neovim.hosts.neovide`
            "keymapp"
            "zsh-abbr"
          ];
      };
    };

    # Lisette toolchain pinned by the tack `lisette` input. Kept separate
    # from `default` so per-system packages can extend plain pkgs with it
    # (pkgs-by-name evaluates packages/ with unoverlaid pkgs).
    overlays.lisette = final: prev: {
      buildLisetteModule = buildLisetteModule final;
      lisette = prev.lisette.overrideAttrs (old: {
        src = inputs.lisette;
        inherit (inputs._meta.lisette) version;
        cargoDeps = final.rustPlatform.importCargoLock {
          lockFile = "${inputs.lisette}/Cargo.lock";
        };
        # Upstream's CLI tests look for a debug build at target/debug/lis.
        preCheck = (old.preCheck or "") + /* sh */ ''
          mkdir -p target/debug
          ln -s "$PWD/target/${final.stdenv.hostPlatform.rust.rustcTarget}/release/lis" target/debug/lis
        '';
      });
    };

    overlays = {
      default = final: _prev: {
        stable = import inputs.nixpkgs-stable {
          inherit (final.stdenv.hostPlatform) system;
          inherit (final) config;
        };

        inherit (final.local) nushell;
      };
    };
  };

  perSystem =
    { pkgs, ... }:
    {
      packages.secret-proxy = (pkgs.extend self.overlays.lisette).buildLisetteModule {
        src = ../../packages/secret-proxy;
        vendorHash = "sha256-JdSGoZQU9AQZ5z23yekVSgyNDniM+1Q+/hZ8dp5Iu2I=";
      };
      packages.preview-publisher = (pkgs.extend self.overlays.lisette).buildLisetteModule {
        src = ../../packages/preview-publisher;
        vendorHash = "sha256-JdSGoZQU9AQZ5z23yekVSgyNDniM+1Q+/hZ8dp5Iu2I=";
      };
    };
}
