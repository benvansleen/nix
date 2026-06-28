{
  dockerTools,
  lib,
  cacert,
  coreutils,
  dns-root-data,
  unbound,
  writeShellApplication,
}:

let
  unbound-entrypoint = writeShellApplication {
    name = "unbound-entrypoint";
    runtimeInputs = [
      coreutils
      unbound
    ];
    text = ''
      mkdir -p /var/lib/unbound
      if [ ! -s /var/lib/unbound/root.key ]; then
        cp ${dns-root-data}/root.key /var/lib/unbound/root.key
        chmod 0644 /var/lib/unbound/root.key
      fi
      unbound-anchor -a /var/lib/unbound/root.key || true
      exec unbound -d
    '';
  };
in
dockerTools.buildLayeredImage {
  name = "unbound";
  tag = unbound.version;
  contents = [
    cacert
    dockerTools.caCertificates
    unbound-entrypoint
  ];
  config.Cmd = [ (lib.getExe unbound-entrypoint) ];
}
