# jail.nix integration
#
# Per-package specs in `flake.jailedPackages` (declared next to each
# program's module, e.g. programs/opencode.nix) drive three things,
# all defined in this file:
#   1. flake.overlays.jailed — mkOverlay + custom combinators. For each
#      spec, permissions are composed as: [resetBase prelude]
#      [persisted home from spec.home] [spec.permissions …].
#   2. Impermanence: jail-persist (HM + NixOS) modules translate
#      spec.home into persist entries. They are imported automatically
#      by the impermanence modules, so importing impermanence is
#      sufficient — without it, private homes are ephemeral.
#
# spec.home (see options below):
#   null                  — no private home; jail sees only what its
#                           permissions bind in
#   "<name>"    (string)  — HM user home at
#                           ~/.local/share/jail.nix/home/<name>,
#                           bind-mounted over ~ (upstream persist-home)
#   { name; user; … }     — system home at /var/lib/jail.nix/home/<name>,
#                           set as HOME (persist-system-home combinator)

# nib: ignore-file[ambiguous-with, shadowed-binding]
{
  inputs,
  self,
  lib,
  ...
}:

{
  options.flake.jailedPackages = lib.mkOption {
    type =
      with lib;
      with types;
      attrsOf (submodule {
        options = {
          home = mkOption {
            type = nullOr (oneOf [
              (strMatching ".+") # HM user home: ~/.local/share/jail.nix/home/<name>
              (submodule {
                # system home: /var/lib/jail.nix/home/<name>
                options = {
                  name = mkOption { type = strMatching ".+"; };
                  user = mkOption { type = str; }; # required; "root" explicitly for root services
                  group = mkOption {
                    type = nullOr str;
                    default = null;
                  };
                  mode = mkOption {
                    type = str;
                    default = "0750";
                  };
                };
              })
            ]);
            default = null;
            description = "Private persisted HOME. String = HM user home name; attrset = system home.";
          };
          resetBase = mkEnableOption "reset base permissions before spec perms";
          permissions = mkOption { type = anything; };
        };
      });
    default = { };
    description = "Jailed package specs; consumed by overlays.jailed and the impermanence modules";
  };

  config = {
    flake-file.inputs.jail.url = "sourcehut:~alexdavid/jail.nix";

    flake = {
      overlays.jailed =
        final: prev:
        let
          pkgs = inputs.jail.lib.mkOverlay {
            inherit final prev;
            additionalCombinators = builtin: {
              bind-store-symlink-targets =
                path:
                builtin.add-runtime /* sh */ ''
                  if [ -d "$HOME/${path}" ]; then
                    shopt -s globstar dotglob nullglob
                    for link in "$HOME/${path}"/**; do
                      [ -L "$link" ] || continue
                      target=$link
                      for _ in 1 2 3 4 5 6 7 8 9 10; do
                        [ -L "$target" ] || break
                        next=$(readlink "$target" 2>/dev/null || true)
                        case "$next" in
                          /*) target=$next ;;
                          *) target=$(dirname "$target")/$next ;;
                        esac
                        case "$target" in
                          /nix/store/*)
                            entry=$(printf %s "$target" | cut -d / -f 4)
                            storepath="/nix/store/$entry"
                            if [ -e "$storepath" ]; then
                              RUNTIME_ARGS+=(--ro-bind "$storepath" "$storepath")
                            fi
                        esac
                      done
                    done
                  fi
                '';

              fwd-devshell-env =
                lib.pipe
                  [
                    "IN_NIX_SHELL"
                    "LD_LIBRARY_PATH"
                    "LIBRARY_PATH"
                    "CPATH"
                    "CPLUS_INCLUDE_PATH"
                    "PKG_CONFIG_PATH"
                    "CMAKE_PREFIX_PATH"
                    "NIX_CFLAGS_COMPILE"
                    "NIX_LDFLAGS"
                    "SHELL"
                  ]
                  [ (map builtin.try-fwd-env) builtin.compose ];

              fwd-path =
                {
                  extraPkgs ? [ ],
                }:
                let
                  bins = lib.makeBinPath extraPkgs;
                in
                builtin.add-runtime /* sh */ ''
                  RUNTIME_ARGS+=(--setenv PATH "/bin:${prev.coreutils}/bin${
                    if bins == "" then "" else ":${bins}"
                  }:''${PATH-}")
                '';

              wayland-try = builtin.compose [
                (builtin.try-fwd-env "WAYLAND_DISPLAY")
                (builtin.try-fwd-env "XDG_RUNTIME_DIR")
                (builtin.try-fwd-env "XDG_SESSION_TYPE")
                (builtin.add-runtime /* sh */ ''
                  if [ -n "''${WAYLAND_DISPLAY-}" ] \
                    && [ -n "''${XDG_RUNTIME_DIR-}" ] \
                    && [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]
                  then
                    RUNTIME_ARGS+=(--ro-bind "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" \
                                             "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY")
                  fi
                '')
              ];

              persist-system-home =
                name:
                let
                  p = "/var/lib/jail.nix/home/${name}";
                in
                builtin.compose [
                  (builtin.add-runtime "mkdir -p ${p}")
                  (builtin.set-env "HOME" p)
                  (builtin.rw-bind p p)
                ];
            };
            packages =
              combinators:
              lib.mapAttrs (
                _name: spec:
                lib.flatten [
                  (lib.optional spec.resetBase [
                    combinators.reset
                    combinators.base
                    combinators.fake-passwd
                  ])
                  (lib.optional (spec.home != null) [
                    (
                      if builtins.isString spec.home then
                        combinators.persist-home spec.home
                      else
                        combinators.persist-system-home spec.home.name
                    )
                  ])
                  (spec.permissions {
                    inherit combinators;
                    pkgs = prev;
                  })
                ]
              ) self.jailedPackages;
          };
        in
        lib.mapAttrs (
          name: pkg:
          let
            shareJoin =
              base: exe:
              let
                # the jailed wrapper is a bare script (bin/ only). re-attach the
                # unjailed package's share/ tree (eg desktop entries).
                # shareOnly has no bin/ to collide with.
                shareOnly = final.runCommand "${exe.name or name}-share" { } /* sh */ ''
                  mkdir -p $out
                  if [ -d ${exe}/share ]; then
                    cp -rs ${exe}/share $out/share
                  fi
                '';
                joined = final.symlinkJoin {
                  name = base.name or name;
                  paths = [
                    base
                    shareOnly
                  ];
                  meta = exe.meta or { };
                };
                result =
                  joined
                  // {
                    version = exe.version or "";
                    passthru = (joined.passthru or { }) // {
                      jsonschema = exe.passthru.jsonschema or { };
                    };
                    unjailed = exe;
                  }
                  // lib.optionalAttrs ((base ? override) && (exe ? override)) {
                    override = {
                      __functor = _: cfg: shareJoin (base.override cfg) (exe.override cfg);
                      __functionArgs = {
                        cfg = { };
                      };
                    };
                  };
              in
              result // { jailed = result; };
          in
          shareJoin pkg pkg.unjailed
        ) pkgs;

      modules = {
        nixos.jail-persist = { lib, ... }: {
          config.persist.directories = lib.pipe self.jailedPackages [
            builtins.attrValues
            (builtins.filter (s: builtins.isAttrs s.home))
            (map (s: {
              directory = "/var/lib/jail.nix/home/${s.home.name}";
              inherit (s.home) user mode;
              group = if s.home.group != null then s.home.group else s.home.user;
            }))
          ];
        };

        homeManager.jail-persist = { lib, ... }: {
          config.persist.directories = lib.pipe self.jailedPackages [
            builtins.attrValues
            (builtins.filter (s: builtins.isString s.home))
            (map (s: ".local/share/jail.nix/home/${s.home}"))
          ];
        };
      };
    };
  };
}
