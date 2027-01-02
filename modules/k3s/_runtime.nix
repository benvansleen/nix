# The entrypoint is mounted read-only. Its store references pin both the
# application and its runtime facilities for the lifetime of this revision.
{
  pkgs,
  name,
  entrypoint,
}:
{
  init ? true,
  account ? null,
  setupAccount ? null,
  fhs ? null,
  setup ? "",
  user ? null,
  group ? null,
  ambientCapabilities ? [ ],
  shell ? false,
  certificates ? false,
  timezones ? false,
  configFiles ? { },
}:
let
  inherit (pkgs) lib;
  exe = lib.escapeShellArg entrypoint;
  # Keep strict ownership checks inside the read-only entrypoint mount.
  installConfig = lib.concatStrings (
    lib.mapAttrsToList (
      relative: text:
      assert lib.all (part: builtins.match "[a-zA-Z0-9_-][a-zA-Z0-9_.-]*" part != null) (
        lib.splitString "/" relative
      );
      ''
        install -Dm444 ${pkgs.writeText "runtime-config" text} "$out/config/${relative}"
      ''
    ) configFiles
  );
  validId = id: builtins.isInt id && id > 0 && id < 4294967295;
  drop = user != null;
  identity = if drop then setupAccount else account;
  root =
    (pkgs.buildFHSEnv {
      name = "${name}-runtime";
      targetPkgs = _: fhs pkgs;
    }).fhsenv;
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
    ${lib.optionalString (fhs != null) ''
      export PATH=/usr/bin:/usr/sbin
      # No Bubblewrap init or writable ld.so.cache in this container.
      export LD_LIBRARY_PATH=/usr/lib64
      export LOCALE_ARCHIVE=/usr/lib/locale/locale-archive
    ''}
    ${lib.optionalString certificates "export SSL_CERT_FILE=/entrypoint/ca-bundle.crt"}
    ${lib.optionalString timezones "export TZDIR=/entrypoint/zoneinfo"}
    ${if builtins.isFunction setup then setup pkgs else setup}
    exec ${lib.escapeShellArgs command} "$@"
  '';
in
assert lib.assertMsg (builtins.isBool init) "Invalid ${name} runtime.init";
assert lib.assertMsg (setupAccount == null || drop) "${name}: setupAccount requires privilege drop";
assert lib.assertMsg (
  account == null || (validId account.uid && validId account.gid && !drop && setup == "")
) "${name}: a Kubernetes account requires positive IDs and cannot use privileged setup";
assert lib.assertMsg (
  (user == null && group == null) || (validId user && validId group)
) "${name}: runtime.user and runtime.group must be specified together as positive numeric IDs";
assert lib.assertMsg (
  ambientCapabilities == [ ]
  || (
    drop
    && lib.all (
      cap: builtins.match "net_(bind_service|raw|admin)|sys_nice" cap != null
    ) ambientCapabilities
  )
) "${name}: ambient capabilities require a runtime user and group";
pkgs.runCommand "${name}-entrypoint" { } ''
  test -f ${exe}
  test -x ${exe}
  mkdir "$out"
  ${installConfig}
  ln -s ${launcher} "$out/run"
  ${lib.optionalString (identity != null) (
    let
      account = identity;
      uid = toString (if drop then user else account.uid);
      gid = toString (if drop then group else account.gid);
      passwd = pkgs.writeText "${name}-passwd" ''
        root:x:0:0:root:/root:/bin/sh
        ${account.name}:x:${uid}:${gid}:${account.description or account.name}:${account.home}:/bin/sh
      '';
      groupFile = pkgs.writeText "${name}-group" ''
        root:x:0:
        ${account.group}:x:${gid}:${account.name}
        ${lib.optionalString (
          account.group != account.name && uid != gid
        ) "${account.name}:x:${uid}:${account.name}"}
      '';
    in
    /* sh */ ''
      mkdir "$out/etc"
      ln -s ${passwd} "$out/etc/passwd"
      ln -s ${groupFile} "$out/etc/group"
    ''
  )}
  ${lib.optionalString (fhs != null) /* sh */ ''
    ln -s ${root} "$out/fhs"
    ln -s fhs/usr/bin "$out/bin"
    test -x "$out/bin/sh"
    test -x "$out/fhs/usr/lib64/${builtins.baseNameOf pkgs.stdenv.cc.bintools.dynamicLinker}"
  ''}
  ${lib.optionalString (shell && fhs == null) /* sh */ ''
    mkdir "$out/bin"
    ln -s ${pkgs.bash}/bin/bash "$out/bin/bash"
    ln -s bash "$out/bin/sh"
  ''}
  ${lib.optionalString certificates /* sh */ ''
    ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt "$out/ca-bundle.crt"
  ''}
  ${lib.optionalString timezones /* sh */ ''
    ln -s ${pkgs.tzdata}/share/zoneinfo "$out/zoneinfo"
  ''}
''
