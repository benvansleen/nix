# Apply separately from the pruned workload stream. The temporary consumer
# selects the node before migration, without starting a second writer.
{ node, service }:
let
  dns = service == "dns";
  names =
    if dns then
      [
        "pihole-etc"
        "dnsmasq"
        "unbound-state"
      ]
    else
      [ "opencode-${node}-data" ];
  metadata = name: {
    inherit name;
    namespace = service;
  };
  claim = name: {
    apiVersion = "v1";
    kind = "PersistentVolumeClaim";
    metadata = metadata name;
    spec = {
      accessModes = [ "ReadWriteOnce" ];
      storageClassName = "local-persistent";
      resources.requests.storage = if dns then "1Gi" else "10Gi";
    };
  };
  consumer = {
    apiVersion = "v1";
    kind = "Pod";
    metadata = metadata "bind-${node}";
    spec = {
      nodeSelector."kubernetes.io/hostname" = node;
      automountServiceAccountToken = false;
      securityContext = {
        runAsNonRoot = true;
        runAsUser = 65534;
        seccompProfile.type = "RuntimeDefault";
      };
      containers = [
        {
          name = "bind";
          image = "registry.k8s.io/pause:3.10";
          securityContext = {
            allowPrivilegeEscalation = false;
            capabilities.drop = [ "ALL" ];
            readOnlyRootFilesystem = true;
          };
          volumeMounts = map (name: {
            inherit name;
            mountPath = "/mnt/${name}";
            readOnly = true;
          }) names;
        }
      ];
      volumes = map (name: {
        inherit name;
        persistentVolumeClaim.claimName = name;
      }) names;
    };
  };
in
assert dns || service == "opencode";
assert builtins.match "[a-z0-9][a-z0-9-]*" node != null;
{
  apiVersion = "v1";
  kind = "List";
  items = map claim names ++ [ consumer ];
}
