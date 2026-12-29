{
  registry,
  env,
  lib,
  pkgs,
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
    images = lib.pipe h.config.services.k3s.images [
      (lib.filter (image: !(image.rollbackOnly or false)))
      (map (image: "${image.imageName}:${image.imageTag}"))
      lib.unique
      (lib.sort builtins.lessThan)
      (
        refs:
        assert lib.elem registry.image refs;
        refs
      )
    ];
    entries = lib.mapAttrs (name: w: {
      path = w.entrypointDrv.outPath;
      rev = revision name;
    }) (workloads h);
  }) hosts;
  objects = lib.concatMap (f: f.source.rendered) env.config.build._applyFiles;
  key = o: "${o.metadata.namespace or "default"}/${o.metadata.name}";
  registrations = env.config.workloadControllers;
  controllers = lib.filter (
    o:
    lib.elem o.kind [
      "Deployment"
      "DaemonSet"
    ]
  ) objects;
  hasEntrypoint =
    o:
    lib.any (v: lib.hasPrefix "/var/lib/k3s-nix/workloads/" (v.hostPath.path or "")) (
      o.spec.template.spec.volumes or [ ]
    );
  # Registration selects the controller; rendered placement and replica count
  # are authoritative. Reject overrides that break the delivery contract.
  policy = lib.mapAttrs (
    id: cfg:
    let
      o = lib.findSingle (
        obj: key obj == id
      ) (throw "Missing ${id}") (throw "Ambiguous ${id}") controllers;
      pod = o.spec.template.spec;
      selector = pod.nodeSelector or { };
      inherit (cfg) containers;
      valid =
        name:
        let
          rev = revision name;
        in
        (selector."workloads.vansleen.dev/${name}-${rev}" or null) == "true"
        && lib.any (
          v:
          v.name == "entrypoint-${name}"
          && (v.hostPath.path or "") == "/var/lib/k3s-nix/workloads/${name}/${rev}"
        ) pod.volumes
        && lib.any (
          c:
          c.name == name
          && (c.image or null) == registry.image
          && (c.imagePullPolicy or null) == "Never"
          && (c.command or [ ]) == [ "/entrypoint/run" ]
          && lib.any (
            m: m.name == "entrypoint-${name}" && m.mountPath == "/entrypoint" && (m.readOnly or false)
          ) c.volumeMounts
        ) pod.containers;
      targets = lib.filter (
        node:
        (selector."kubernetes.io/hostname" or node) == node
        && lib.all (name: builtins.hasAttr name runtime.${node}.entries) containers
      ) (builtins.attrNames hosts);
    in
    assert lib.assertMsg (
      cfg.daemon == (o.kind == "DaemonSet")
      && targets != [ ]
      && containers != [ ]
      && lib.all valid containers
      &&
        lib.sort builtins.lessThan containers == lib.sort builtins.lessThan (
          map (c: c.name) (lib.filter (c: (c.command or [ ]) == [ "/entrypoint/run" ]) pod.containers)
        )
    ) "Invalid workload registration for ${id}";
    cfg
    // {
      inherit targets;
      replicas = o.spec.replicas or 1;
    }
  ) registrations;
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
    assert lib.assertMsg (lib.all (
      o: !hasEntrypoint o || builtins.hasAttr (key o) registrations
    ) controllers) "Unregistered Nix workload";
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
