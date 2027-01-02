{ inputs, ... }:

{
  flake-file.inputs.lisette = {
    url = "gh:ivov/lisette";
    flake = false;
    tag = "lisette-v{version}";
  };

  flake = {
    overlays.lisette = final: prev: {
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

      # Adapted from lisette2nix: emit Lisette to Go inside a Go module build.
      buildLisetteModule =
        {
          src,
          vendorHash,
          lisette ? final.lisette,
          passthru ? { },
          buildGoModule ? final.buildGoModule,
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
        assert final.lib.assertMsg (
          vendorHash != null
        ) "Lisette requires a vendorHash for the offline Go proxy";
        buildGoModule (
          {
            pname = project.name;
            inherit (project) version;
            subPackages = [ "." ];

            # `lis emit` excludes test files, so the default Go check phase
            # finds nothing to run. Run the Lisette test suite instead,
            # resolving the prelude from the module cache populated by
            # modBuildPhase (offline).
            checkPhase = /* sh */ ''
              runHook preCheck
              export HOME="$TMPDIR" GOWORK=off GOTOOLCHAIN=local GOPROXY=off GOFLAGS="-mod=mod"
              (cd "$NIX_BUILD_TOP/$sourceRoot" && lis test)
              runHook postCheck
            '';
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
    };
  };
}
