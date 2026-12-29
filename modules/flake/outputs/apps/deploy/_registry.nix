{ self, lib }:

let
  hosts = lib.mapAttrs' (_: h: lib.nameValuePair h.config.networking.hostName h) (
    lib.filterAttrs (_: h: h.config.services.k3s.enable or false) self.nixosConfigurations
  );
  system = h: h.pkgs.stdenv.hostPlatform.system;
  workloads = h: h.config.modules.k3s.workloads;
  targets = name: lib.filterAttrs (_: h: builtins.hasAttr name (workloads h)) hosts;
  revision =
    name:
    let
      variants = lib.mapAttrsToList (
        node: h:
        let
          w = (workloads h).${name};
        in
        {
          inherit node;
          arch = system h;
          paths = [
            w.package.outPath
            w.entrypoint
            w.entrypointDrv.outPath
          ];
        }
      ) (targets name);
      perSystem = lib.mapAttrs (
        arch: xs:
        let
          paths = lib.unique (map (x: x.paths) xs);
        in
        if builtins.length paths == 1 then
          builtins.head paths
        else
          throw "${name}: conflicting ${arch} registrations: ${builtins.toJSON xs}"
      ) (lib.groupBy (x: x.arch) variants);
    in
    builtins.substring 0 16 (
      builtins.hashString "sha256" (builtins.unsafeDiscardStringContext (builtins.toJSON perSystem))
    );
  image = (import ./_image.nix).reference;
  runtimeClosure = lib.mapAttrs (
    _: h:
    h.pkgs.closureInfo {
      rootPaths = lib.concatMap (w: [
        w.package
        w.entrypointDrv
      ]) (builtins.attrValues (workloads h));
    }
  ) hosts;
  server = lib.findSingle (
    n: hosts.${n}.config.services.k3s.role == "server"
  ) (throw "Missing k3s server") (throw "Expected a single k3s server") (builtins.attrNames hosts);
in
{
  inherit
    hosts
    server
    revision
    runtimeClosure
    image
    workloads
    ;
  mkNixContainer =
    {
      name,
      package,
      executable ? null,
      writableRoot ? false,
      runtime ? { },
    }:
    let
      nodes = builtins.attrNames (targets name);
      rev = revision name;
      volume = "entrypoint-${name}";
      account = runtime.account or null;
    in
    {
      inherit name;
      nixosModule =
        { pkgs, ... }:
        let
          pkg = package pkgs;
          entrypoint = if executable == null then lib.getExe pkg else lib.getExe' pkg executable;
        in
        {
          modules.k3s.workloads.${name} = {
            package = pkg;
            inherit entrypoint;
            entrypointDrv = import ./_runtime.nix { inherit pkgs name entrypoint; } runtime;
          };
        };
      podSpec =
        assert lib.assertMsg (nodes != [ ]) "No k3s node registered ${name}";
        assert lib.assertMsg (
          builtins.match "[a-z0-9][a-z0-9-]{0,45}" name != null
        ) "Invalid workload name: ${name}";
        {
          nodeSelector = {
            "workloads.vansleen.dev/${name}-${rev}" = "true";
          }
          // lib.optionalAttrs (builtins.length nodes == 1) {
            "kubernetes.io/hostname" = builtins.head nodes;
          };
          volumes = {
            store.hostPath = {
              path = "/nix/store";
              type = "Directory";
            };
            ${volume}.hostPath = {
              path = "/var/lib/k3s-nix/workloads/${name}/${rev}";
              type = "Directory";
            };
          };
          containers.${name} = {
            inherit image;
            imagePullPolicy = "Never";
            command = [ "/entrypoint/run" ];
            securityContext = {
              readOnlyRootFilesystem = !writableRoot;
              capabilities.drop = [ "ALL" ];
            }
            // lib.optionalAttrs ((runtime.user or null) == null) {
              runAsNonRoot = true;
              allowPrivilegeEscalation = false;
            }
            // lib.optionalAttrs (account != null) {
              runAsUser = account.uid;
              runAsGroup = account.gid;
            };
            volumeMounts = {
              "/nix/store" = {
                name = "store";
                readOnly = true;
              };
              "/entrypoint" = {
                name = volume;
                readOnly = true;
              };
            };
          };
        }
        // lib.optionalAttrs (builtins.length nodes > 1) {
          affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms = [
            {
              matchExpressions = [
                {
                  key = "kubernetes.io/hostname";
                  operator = "In";
                  values = nodes;
                }
              ];
            }
          ];
        };
    };
}
