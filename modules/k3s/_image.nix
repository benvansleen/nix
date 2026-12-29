let
  # Each tag names an immutable filesystem contract on every architecture.
  # Keep old definitions in images while retained deployments reference them.
  v1 = {
    name = "localhost/nix-workload";
    tag = "v1";
    # Keep workloads without an explicit security context unprivileged.
    config.User = "65535:65535";
    extraCommands = ''
      mkdir -p bin dev etc entrypoint nix/store proc run sys tmp var
      chmod 1777 tmp
    '';
  };
  # Only stable paths belong here. Optional links resolve through the
  # workload's read-only entrypoint; never embed a Nix store dependency.
  v2 = v1 // {
    tag = "v2";
    extraCommands = v1.extraCommands + ''
      mkdir -p etc/ssl/certs usr/share
      ln -s /run var/run
      ln -s /entrypoint/bin/bash bin/bash
      ln -s /entrypoint/bin/bash bin/sh
      ln -s /entrypoint/ca-bundle.crt etc/ssl/certs/ca-certificates.crt
      ln -s /entrypoint/zoneinfo usr/share/zoneinfo
    '';
  };
  current = v1 // {
    tag = "v3";
    extraCommands = v1.extraCommands + ''
      rmdir bin
      mkdir -p etc/ssl/certs usr/share
      ln -s /run var/run
      ln -s /entrypoint/etc/passwd etc/passwd
      ln -s /entrypoint/etc/group etc/group
      ln -s /entrypoint/ca-bundle.crt etc/ssl/certs/ca-certificates.crt
      ln -s /entrypoint/zoneinfo usr/share/zoneinfo
      ln -s /entrypoint/bin usr/bin
      for dir in sbin lib lib64 libexec; do
        ln -s /entrypoint/fhs/usr/$dir usr/$dir
      done
      for dir in bin sbin lib lib64; do
        ln -s /usr/$dir $dir
      done
    '';
  };
in
{
  reference = "${current.name}:${current.tag}";
  images =
    pkgs:
    let
      retained = recipe: (pkgs.dockerTools.buildImage recipe) // { rollbackOnly = true; };
    in
    [
      (pkgs.dockerTools.buildImage current)
      (retained v2)
      (retained v1)
    ];
}
