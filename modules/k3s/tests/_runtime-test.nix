{ pkgs }:
let
  mk = import ../_runtime.nix {
    inherit pkgs;
    name = "probe";
    entrypoint = "${pkgs.python3}/bin/python3";
  };
  plain = mk { };
  full = mk { fhs = p: [ p.hello ]; };
  direct = mk { init = false; };
  # A Nix builder cannot change UID. Check the requested credentials and
  # hand off to real setpriv with an unprivileged operation instead.
  checkDrop = pkgs.writeShellScriptBin "setpriv" ''
    set -eu
    test "$PREPARED" = yes
    test "$1" = --reuid=1000
    test "$2" = --regid=100
    test "$3" = --clear-groups
    test "$4" = --inh-caps=+net_bind_service,+net_raw
    test "$5" = --ambient-caps=+net_bind_service,+net_raw
    test "$6" = --
    test "$7" = ${pkgs.lib.getExe pkgs.tini}
    shift 6
    exec ${pkgs.lib.getExe' pkgs.util-linux "setpriv"} --no-new-privs -- "$@"
  '';
  setup =
    import ../_runtime.nix
      {
        pkgs = pkgs // {
          util-linux = checkDrop;
        };
        name = "setup-probe";
        entrypoint = "${pkgs.python3}/bin/python3";
      }
      {
        user = 1000;
        group = 100;
        setupAccount = {
          inherit (account) name group home;
        };
        ambientCapabilities = [
          "net_bind_service"
          "net_raw"
        ];
        setup = ''
          test "$SSL_CERT_FILE" = /entrypoint/ca-bundle.crt
          test "$TZDIR" = /entrypoint/zoneinfo
          export PREPARED=yes
        '';
        certificates = true;
        shell = true;
        timezones = true;
      };
  failed = mk { setup = "false"; };
  account = {
    name = "probe";
    uid = 1000;
    gid = 100;
    group = "users";
    home = "/home/probe";
  };
  nonroot = mk { inherit account; };
  rejected = args: !(builtins.tryEval (mk args).outPath).success;
in
assert rejected {
  account = account // {
    uid = 0;
  };
};
assert rejected {
  inherit account;
  setup = "true";
};
assert rejected {
  inherit account;
  user = 1000;
  group = 100;
};
assert
  nonroot.outPath != (mk {
    account = account // {
      home = "/other";
    };
  }).outPath;
assert rejected { init = "after-setup"; };
assert rejected { setupAccount = account; };
assert rejected { user = 1000; };
assert rejected { group = 100; };
assert rejected {
  user = 0;
  group = 100;
};
assert rejected { ambientCapabilities = [ "net_admin" ]; };
assert
  !(rejected {
    user = 1000;
    group = 100;
    ambientCapabilities = [ "sys_nice" ];
  });
assert (mk { certificates = true; }).outPath != plain.outPath;
assert (mk { shell = true; }).outPath != plain.outPath;
assert (mk { timezones = true; }).outPath != plain.outPath;
assert direct.outPath != plain.outPath;
pkgs.runCommand "check-workload-runtime" { } ''
  grep -Fx 'probe:x:1000:100:probe:/home/probe:/bin/sh' ${nonroot}/etc/passwd
  grep -Fx 'users:x:100:probe' ${nonroot}/etc/group
  if grep -q setpriv ${nonroot}/run; then exit 1; fi
  for path in init bin/bash ca-bundle.crt zoneinfo; do
    test ! -L "${plain}/$path"
  done
  test ! -L ${setup}/init
  test -x ${setup}/bin/bash
  test -x ${setup}/bin/sh
  grep -Fx 'probe:x:1000:100:probe:/home/probe:/bin/sh' ${setup}/etc/passwd
  grep -Fx 'users:x:100:probe' ${setup}/etc/group
  test ! -e ${plain}/fhs
  test -x ${full}/bin/hello
  test -x ${full}/bin/env
  test -x ${full}/bin/sh
  grep -Fx 'export LD_LIBRARY_PATH=/usr/lib64' ${full}/run
  test -s ${setup}/ca-bundle.crt
  test -f ${setup}/zoneinfo/UTC
  ${direct}/run -c 'import sys; assert sys.argv[1:] == ["a b", "", "--flag"]' "a b" "" --flag
  # The Nix builder already has PID 1. Exercise Tini's equivalent subreaper mode.
  export TINI_SUBREAPER=1
  ${pkgs.python3}/bin/python3 ${./test_runtime.py} ${plain}/run
  ${pkgs.python3}/bin/python3 ${./test_runtime.py} ${setup}/run
  ${failed}/run -c 'raise SystemExit(42)' && exit 1 || test "$?" = 1
  touch "$out"
''
