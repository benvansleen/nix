# Temporary read-only first consumer while applications still use hostPath.
node: names: {
  spec = {
    nodeSelector."kubernetes.io/hostname" = node;
    automountServiceAccountToken = false;
    securityContext = {
      runAsNonRoot = true;
      runAsUser = 65534;
      seccompProfile.type = "RuntimeDefault";
    };
    containers.bind = {
      image = "registry.k8s.io/pause:3.10";
      securityContext = {
        allowPrivilegeEscalation = false;
        capabilities.drop = [ "ALL" ];
        readOnlyRootFilesystem = true;
      };
      volumeMounts = builtins.listToAttrs (
        map (name: {
          name = "/mnt/${name}";
          value = {
            inherit name;
            readOnly = true;
          };
        }) names
      );
    };
    volumes = builtins.listToAttrs (
      map (name: {
        inherit name;
        value.persistentVolumeClaim.claimName = name;
      }) names
    );
  };
}
