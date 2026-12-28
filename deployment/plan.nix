{
  registry,
  env,
  lib,
  pkgs,
  overrides ? { },
}:
let
  inherit (registry)
    hosts
    revision
    runtimeClosure
    workloads
    ;
  runtime = lib.mapAttrs (node: h: {
    bundle = runtimeClosure.${node}.outPath;
    entries = lib.mapAttrs (name: w: {
      path = w.entrypointDrv.outPath;
      rev = revision name;
    }) (workloads h);
  }) hosts;
  objects = lib.concatMap (f: f.source.rendered) env.config.build._applyFiles;
  key = o: "${o.metadata.namespace or "default"}/${o.metadata.name}";
  # Derive verification targets from the rendered pod, including per-host
  # DaemonSets. Require the intersection of every container's registration.
  controller =
    o:
    let
      pod = o.spec.template.spec;
      selector = pod.nodeSelector or { };
      containers = map (c: c.name) (
        lib.filter (c: (c.command or [ ]) == [ "/entrypoint/run" ]) pod.containers
      );
      mounts = lib.filter (v: lib.hasPrefix "/var/lib/k3s-nix/workloads/" (v.hostPath.path or "")) (
        pod.volumes or [ ]
      );
      targets = lib.filter (
        node:
        (selector."kubernetes.io/hostname" or node) == node
        && lib.all (name: builtins.hasAttr name runtime.${node}.entries) containers
      ) (builtins.attrNames hosts);
      gated = lib.all (
        name: (selector."workloads.vansleen.dev/${name}-${revision name}" or null) == "true"
      ) containers;
      cfg = {
        required = false;
        verificationTimeoutSeconds = 300;
      }
      // (overrides.${key o} or { });
    in
    assert lib.assertMsg (
      builtins.length mounts == builtins.length containers
    ) "Unexpected command or entrypoint mount in ${key o}; check legacy overrides";
    lib.optional (containers != [ ]) (
      lib.nameValuePair (key o) (
        assert lib.assertMsg (gated && targets != [ ]) "Missing revision gate or target for ${key o}";
        assert lib.assertMsg (lib.types.ints.positive.check cfg.verificationTimeoutSeconds)
          "Invalid timeout for ${key o}";
        cfg
        // {
          inherit containers targets;
          daemon = o.kind == "DaemonSet";
          replicas = o.spec.replicas or 1;
        }
      )
    );
  policy = builtins.listToAttrs (
    lib.concatMap controller (
      lib.filter (
        o:
        lib.elem o.kind [
          "Deployment"
          "DaemonSet"
        ]
      ) objects
    )
  );
  refs =
    obj:
    if builtins.isList obj then
      lib.concatMap refs obj
    else if builtins.isAttrs obj then
      lib.concatMap (
        k:
        let
          r = obj.${k};
        in
        if
          lib.elem k [
            "secretRef"
            "secretKeyRef"
            "secret"
          ]
          && builtins.isAttrs r
        then
          lib.optional (!(r.optional or false)) (r.name or r.secretName or "")
        else if k == "imagePullSecrets" && builtins.isList r then
          map (x: x.name) r
        else
          refs r
      ) (builtins.attrNames obj)
    else
      [ ];
  external = lib.concatMap (
    o:
    map (name: "${o.metadata.namespace or "default"}/${name}") (lib.filter (n: n != "") (refs o.spec))
  ) (lib.filter (o: o ? spec && o.kind != "CustomResourceDefinition") objects);
  # Include OS-managed references used indirectly by chart configuration.
  managed = map (s: "${s.namespace}/${s.name}") hosts.${registry.server}.config.modules.k3s.secrets;
  apply = pkgs.writeShellScript "k3s-apply" ''
    export PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.bash
        pkgs.gnused
        pkgs.gnugrep
        pkgs.findutils
      ]
    }
    exec ${pkgs.bash}/bin/bash ${env.declarativePackage}/apply
  '';
in
{
  spec =
    assert lib.assertMsg (lib.all (name: builtins.hasAttr name policy) (
      builtins.attrNames overrides
    )) "Unknown k3s workload policy";
    {
      inherit runtime policy;
      inherit (registry) image server;
      externalSecrets = lib.subtractLists (map key (lib.filter (o: o.kind == "Secret") objects)) (
        lib.unique (managed ++ external)
      );
      apply = apply.outPath;
      environment = env.environmentPackage.outPath;
      declarative = env.declarativePackage.outPath;
    };
}
