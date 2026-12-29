{ pkgs }:
let
  mk = import ./runtime.nix {
    inherit pkgs;
    name = "probe";
    entrypoint = "${pkgs.python3}/bin/python3";
  };
  plain = mk { };
  direct = mk { init = false; };
  # Use the same exec chain as the privileged wrappers, without requiring
  # root, a writable filesystem, or an /entrypoint mount in a Nix builder.
  setup =
    import ./runtime.nix
      {
        inherit pkgs;
        name = "setup-probe";
        entrypoint = pkgs.writeShellScript "setup" ''
          test "$SSL_CERT_FILE" = /entrypoint/ca-bundle.crt || exit 1
          test "$TZDIR" = /entrypoint/zoneinfo || exit 1
          exec ${pkgs.lib.getExe' pkgs.util-linux "setpriv"} --no-new-privs \
            "$INIT" -- ${pkgs.python3}/bin/python3 "$@"
        '';
      }
      {
        init = "after-setup";
        certificates = true;
        shell = true;
        timezones = true;
      };
in
assert (mk { certificates = true; }).outPath != plain.outPath;
assert (mk { shell = true; }).outPath != plain.outPath;
assert (mk { timezones = true; }).outPath != plain.outPath;
assert direct.outPath != plain.outPath;
pkgs.runCommand "check-workload-runtime" { } ''
  for path in init bin/bash ca-bundle.crt zoneinfo; do
    test ! -L "${plain}/$path"
  done
  test -x ${setup}/init
  test -x ${setup}/bin/bash
  test -s ${setup}/ca-bundle.crt
  test -f ${setup}/zoneinfo/UTC
  ${direct}/run -c 'import sys; assert sys.argv[1:] == ["a b", "", "--flag"]' "a b" "" --flag
  # The Nix builder already has PID 1. Exercise Tini's equivalent subreaper mode.
  export TINI_SUBREAPER=1
  ${pkgs.python3}/bin/python3 ${../test_runtime.py} ${plain}/run
  INIT=${setup}/init ${pkgs.python3}/bin/python3 ${../test_runtime.py} ${setup}/run
  touch "$out"
''
