# The entrypoint is mounted read-only. Its store references pin both the
# application and its runtime facilities for the lifetime of this revision.
{
  pkgs,
  name,
  entrypoint,
}:
{
  init ? true,
  shell ? false,
  certificates ? false,
  timezones ? false,
}:
let
  inherit (pkgs) lib;
  exe = lib.escapeShellArg entrypoint;
  tini = lib.getExe pkgs.tini;
  launcher = pkgs.writeShellScript "${name}-run" ''
    ${lib.optionalString certificates "export SSL_CERT_FILE=/entrypoint/ca-bundle.crt"}
    ${lib.optionalString timezones "export TZDIR=/entrypoint/zoneinfo"}
    exec ${lib.optionalString (init == true) "${tini} -- "}${exe} "$@"
  '';
in
assert lib.assertMsg (builtins.isBool init || init == "after-setup") "Invalid ${name} runtime.init";
pkgs.runCommand "${name}-entrypoint" { } ''
  test -f ${exe}
  test -x ${exe}
  mkdir "$out"
  ln -s ${launcher} "$out/run"
  ${lib.optionalString (init == "after-setup") ''
    ln -s ${tini} "$out/init"
  ''}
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
