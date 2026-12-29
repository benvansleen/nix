# The entrypoint is mounted read-only. Its store references pin both the
# application and its runtime facilities for the lifetime of this revision.
{
  pkgs,
  name,
  entrypoint,
}:
{
  init ? true,
  setup ? "",
  user ? null,
  group ? null,
  ambientCapabilities ? [ ],
  shell ? false,
  certificates ? false,
  timezones ? false,
}:
let
  inherit (pkgs) lib;
  exe = lib.escapeShellArg entrypoint;
  validId = id: builtins.isInt id && id > 0 && id < 4294967295;
  drop = user != null;
  caps = lib.concatMapStringsSep "," (cap: "+${cap}") ambientCapabilities;
  command =
    lib.optionals drop (
      [
        (lib.getExe' pkgs.util-linux "setpriv")
        "--reuid=${toString user}"
        "--regid=${toString group}"
        "--clear-groups"
      ]
      ++ lib.optionals (ambientCapabilities != [ ]) [
        "--inh-caps=${caps}"
        "--ambient-caps=${caps}"
      ]
      ++ [ "--" ]
    )
    ++ lib.optionals init [
      (lib.getExe pkgs.tini)
      "--"
    ]
    ++ [ entrypoint ];
  launcher = pkgs.writeShellScript "${name}-run" ''
    set -euo pipefail
    ${lib.optionalString certificates "export SSL_CERT_FILE=/entrypoint/ca-bundle.crt"}
    ${lib.optionalString timezones "export TZDIR=/entrypoint/zoneinfo"}
    ${if builtins.isFunction setup then setup pkgs else setup}
    exec ${lib.escapeShellArgs command} "$@"
  '';
in
assert lib.assertMsg (builtins.isBool init) "Invalid ${name} runtime.init";
assert lib.assertMsg (
  (user == null && group == null) || (validId user && validId group)
) "${name}: runtime.user and runtime.group must be specified together as positive numeric IDs";
assert lib.assertMsg (
  ambientCapabilities == [ ]
  || (
    drop && lib.all (cap: builtins.match "net_(bind_service|raw|admin)" cap != null) ambientCapabilities
  )
) "${name}: ambient network capabilities require a runtime user and group";
pkgs.runCommand "${name}-entrypoint" { } ''
  test -f ${exe}
  test -x ${exe}
  mkdir "$out"
  ln -s ${launcher} "$out/run"
  ${lib.optionalString shell ''
    mkdir "$out/bin"
    ln -s ${pkgs.bash}/bin/bash "$out/bin/bash"
  ''}
  ${lib.optionalString certificates ''
    ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt "$out/ca-bundle.crt"
  ''}
  ${lib.optionalString timezones ''
    ln -s ${pkgs.tzdata}/share/zoneinfo "$out/zoneinfo"
  ''}
''
