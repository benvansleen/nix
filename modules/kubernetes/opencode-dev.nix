{ self, lib, ... }:

let
  namespace = "opencode-dev";
  account = "opencode";
  # CEL requires homogeneous map literals. Use Kubernetes object types for
  # affinity fields that mix strings, lists, integers and nested objects.
  term = "Object.spec.affinity.nodeAffinity.preferredDuringSchedulingIgnoredDuringExecution";
  cleaner = self.lib.mkNixContainer {
    name = "opencode-dev-cleaner";
    package =
      pkgs:
      pkgs.writeScriptBin "opencode-dev-cleaner" ''
        #!${pkgs.python3}/bin/python3 -I
        ${builtins.readFile ./_opencode_cleanup.py}
      '';
    executable = "opencode-dev-cleaner";
  };
  read = [
    "get"
    "list"
    "watch"
  ];
  manage = lib.flatten [
    read
    "create"
    "update"
    "patch"
    "delete"
    "deletecollection"
  ];
  workloads = verbs: [
    {
      apiGroups = [ "" ];
      resources = [
        "pods"
        "services"
        "configmaps"
        "secrets"
        "persistentvolumeclaims"
      ];
      inherit verbs;
    }
    {
      apiGroups = [ "apps" ];
      resources = [
        "deployments"
        "statefulsets"
      ];
      inherit verbs;
    }
    {
      apiGroups = [ "batch" ];
      resources = [ "jobs" ];
      inherit verbs;
    }
  ];
  routes = verbs: {
    apiGroups = [ "gateway.networking.k8s.io" ];
    resources = [ "httproutes" ];
    inherit verbs;
  };
  binding = name: {
    roleRef = {
      apiGroup = "rbac.authorization.k8s.io";
      kind = "Role";
      inherit name;
    };
    subjects = [
      {
        kind = "ServiceAccount";
        namespace = account;
        inherit name;
      }
    ];
  };
  # Bind by immutable namespace name. Include controller-created objects
  # (notably StatefulSet claims), not just requests made by OpenCode.
  guards = kataEnabled: {
    services = {
      expression = ''
        object.spec.type == 'ClusterIP' &&
        (!has(object.spec.externalIPs) || size(object.spec.externalIPs) == 0) &&
        (!has(object.metadata.annotations) ||
          object.metadata.annotations.all(k, !k.startsWith('tailscale.com/')))
      '';
      message = "Development services must be internal ClusterIP services";
    };
    persistentvolumeclaims = {
      expression = ''
        has(object.spec.storageClassName) && object.spec.storageClassName == 'local-disposable' &&
        (!has(object.metadata.annotations) || !('volumeType' in object.metadata.annotations))
      '';
      message = "Development PVCs must specify storageClassName: local-disposable";
    };
    secrets = {
      expression = "object.type != 'kubernetes.io/service-account-token'";
      message = "Service account token secrets are disabled";
    };
    pods = {
      # While Kata is enabled, runtimeClassName is required: Kata
      # gives every sandbox Pod its own VM/guest kernel (see
      # kubernetes/kata.nix). Storage helpers run in local-path-storage.
      expression = ''
        object.spec.serviceAccountName == 'default' &&
        ${lib.optionalString kataEnabled "has(object.spec.runtimeClassName) && object.spec.runtimeClassName == 'kata-qemu' &&\n"}
        (!has(object.spec.automountServiceAccountToken) || !object.spec.automountServiceAccountToken) &&
        (!has(object.spec.volumes) || object.spec.volumes.all(v,
          !has(v.projected) || v.projected.sources.all(s, !has(s.serviceAccountToken))))
      '';
      message =
        "Development pods must use the default identity without API tokens"
        + lib.optionalString kataEnabled " and run on the kata-qemu runtime";
    };
    # The only external names available in the sandbox. Routes must
    # stay on single-label *.opencode-dev.vansleen.dev hostnames, attach
    # only to the dedicated listener, and backend only onto Services in
    # this namespace (no cross-namespace ReferenceGrant needed/allowed).
    httproutes = {
      apiGroup = "gateway.networking.k8s.io";
      apiVersion = "v1";
      expression = ''
        has(object.spec.hostnames) && size(object.spec.hostnames) >= 1 &&
        object.spec.hostnames.all(h,
          h.matches('^[a-z0-9]([-a-z0-9]*[a-z0-9])?\\.opencode-dev\\.vansleen\\.dev$')) &&
        size(object.spec.parentRefs) >= 1 &&
        object.spec.parentRefs.all(p,
          p.name == 'public' && has(p.namespace) && p.namespace == 'gateway' &&
          has(p.sectionName) && p.sectionName == 'websecure-opencode-dev' &&
          (!has(p.kind) || p.kind == 'Gateway') &&
          (!has(p.group) || p.group == 'gateway.networking.k8s.io')) &&
        object.spec.rules.all(r,
          (!has(r.filters) || size(r.filters) == 0) &&
          has(r.backendRefs) && size(r.backendRefs) > 0 &&
          r.backendRefs.all(b,
            (!has(b.filters) || size(b.filters) == 0) &&
            (!has(b.kind) || b.kind == 'Service') &&
            (!has(b.group) || b.group == "") &&
            (!has(b.namespace) || b.namespace == 'opencode-dev')))
      '';
      message = "Development HTTPRoutes require *.opencode-dev.vansleen.dev, the public gateway's websecure-opencode-dev listener, same-namespace Service backends and no filters";
    };
  };
  perGuard =
    kataEnabled: f:
    lib.mapAttrs' (
      resource: rule:
      let
        name = "${namespace}-${resource}";
      in
      lib.nameValuePair name (f name resource rule)
    ) (guards kataEnabled);
in
{
  flake.modules.nixos."k3s/server".imports = [ cleaner.nixosModule ];
  flake.modules.kubernetes.opencode-dev = { config, ... }: {
    config = lib.mkIf config.modules.opencode.enable {
      workloadControllers."${account}/${cleaner.name}".containers = [ cleaner.name ];
      # The cleaner must run outside the namespace where OpenCode can exec.
      applications.opencode.resources = {
        serviceAccounts.${cleaner.name} = { };
        deployments.${cleaner.name}.spec = {
          replicas = 1;
          strategy.type = "Recreate";
          selector.matchLabels.app = cleaner.name;
          template = {
            metadata.labels.app = cleaner.name;
            spec = lib.mkMerge [
              cleaner.podSpec
              {
                serviceAccountName = cleaner.name;
                containers.${cleaner.name}.resources = {
                  requests = {
                    cpu = "10m";
                    memory = "32Mi";
                  };
                  limits = {
                    cpu = "100m";
                    memory = "96Mi";
                  };
                };
              }
            ];
          };
        };
      };
      applications.opencode-dev = {
        inherit namespace;
        resources = {
          namespaces.${namespace}.metadata.labels = {
            "pod-security.kubernetes.io/enforce" = "restricted";
            "pod-security.kubernetes.io/audit" = "restricted";
            "pod-security.kubernetes.io/warn" = "restricted";
          };
          serviceAccounts.default.automountServiceAccountToken = false;
          roles.${account}.rules = workloads manage ++ [
            {
              apiGroups = [ "" ];
              resources = [
                "pods/exec"
                "pods/portforward"
              ];
              verbs = [
                "create"
                "get"
              ];
            }
            {
              apiGroups = [ "" ];
              resources = [
                "resourcequotas"
                "limitranges"
              ];
              verbs = read;
            }
            {
              apiGroups = [ "apps" ];
              resources = [
                "deployments/scale"
                "statefulsets/scale"
              ];
              verbs = [
                "get"
                "patch"
                "update"
              ];
            }
            # Hostnames, gateway attachment and backends for these are
            # confined to *.opencode-dev.vansleen.dev by the
            # opencode-dev-httproutes admission guard (see guards).
            (routes (
              read
              ++ [
                "create"
                "update"
                "patch"
                "delete"
              ]
            ))
          ];
          roles.${cleaner.name}.rules =
            let
              verbs = [
                "list"
                "delete"
              ];
            in
            workloads verbs ++ [ (routes verbs) ];
          roleBindings.${cleaner.name} = binding cleaner.name;
          mutatingAdmissionPolicies.opencode-dev-prefer-desktop = lib.mkIf config.modules.kata.enable {
            # Nixidy defaults these resources to v1beta1; k3s serves only v1.
            apiVersion = "admissionregistration.k8s.io/v1";
            spec = {
              failurePolicy = "Ignore";
              reinvocationPolicy = "Never";
              matchConstraints = {
                namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
                resourceRules = [
                  {
                    apiGroups = [ "" ];
                    apiVersions = [ "v1" ];
                    operations = [ "CREATE" ];
                    resources = [ "pods" ];
                  }
                ];
              };
              matchConditions = [
                {
                  name = "unplaced-kata-pod";
                  expression = ''
                    has(object.spec.runtimeClassName) && object.spec.runtimeClassName == 'kata-qemu' &&
                    !has(object.spec.affinity) && !has(object.spec.nodeName) &&
                    (!has(object.spec.nodeSelector) || !('kubernetes.io/hostname' in object.spec.nodeSelector))
                  '';
                }
              ];
              mutations = [
                {
                  patchType = "JSONPatch";
                  jsonPatch.expression = ''
                    [JSONPatch{
                      op: "add", path: "/spec/affinity",
                      value: Object.spec.affinity{
                        nodeAffinity: Object.spec.affinity.nodeAffinity{
                          preferredDuringSchedulingIgnoredDuringExecution: [
                            ${term}{
                              weight: 100,
                              preference: ${term}.preference{
                                matchExpressions: [
                                  ${term}.preference.matchExpressions{
                                    key: "kubernetes.io/hostname",
                                    operator: "In",
                                    values: ["desktop"]
                                  }
                                ]
                              }
                            }
                          ]
                        }
                      }
                    }]
                  '';
                }
              ];
            };
          };
          mutatingAdmissionPolicyBindings.opencode-dev-prefer-desktop = lib.mkIf config.modules.kata.enable {
            apiVersion = "admissionregistration.k8s.io/v1";
            spec.policyName = "opencode-dev-prefer-desktop";
          };
          validatingAdmissionPolicies = perGuard config.modules.kata.enable (
            _: resource: rule: {
              spec = {
                failurePolicy = "Fail";
                matchConstraints = {
                  namespaceSelector.matchLabels."kubernetes.io/metadata.name" = namespace;
                  resourceRules = [
                    {
                      apiGroups = [ rule.apiGroup or "" ];
                      apiVersions = [ rule.apiVersion or "v1" ];
                      operations = [
                        "CREATE"
                        "UPDATE"
                      ];
                      resources = [ resource ];
                    }
                  ];
                };
                # apiGroup/apiVersion select the matched resources
                # above; they are not part of a validation itself.
                validations = [
                  (removeAttrs rule [
                    "apiGroup"
                    "apiVersion"
                  ])
                ];
              };
            }
          );
          validatingAdmissionPolicyBindings = perGuard config.modules.kata.enable (
            name: _: _: {
              spec = {
                policyName = name;
                validationActions = [ "Deny" ];
              };
            }
          );
          resourceQuotas.sandbox.spec.hard = {
            "limits.cpu" = "4";
            "limits.memory" = "8Gi";
            "limits.ephemeral-storage" = "20Gi";
            "requests.storage" = "20Gi";
            "local-persistent.storageclass.storage.k8s.io/persistentvolumeclaims" = "0";
            persistentvolumeclaims = "8";
            pods = "20";
            services = "10";
            "services.nodeports" = "0";
            "services.loadbalancers" = "0";
            secrets = "30";
            configmaps = "30";
            "count/jobs.batch" = "20";
            "count/deployments.apps" = "10";
            "count/statefulsets.apps" = "10";
            "count/httproutes.gateway.networking.k8s.io" = "10";
          };
          limitRanges.defaults.spec.limits = [
            {
              type = "Container";
              default = {
                cpu = "500m";
                memory = "512Mi";
                ephemeral-storage = "1Gi";
              };
              defaultRequest = {
                cpu = "50m";
                memory = "64Mi";
                ephemeral-storage = "64Mi";
              };
            }
            {
              type = "PersistentVolumeClaim";
              max.storage = "10Gi";
            }
          ];
          networkPolicies.sandbox.spec = {
            podSelector = { };
            policyTypes = [
              "Ingress"
              "Egress"
            ];
            ingress = [
              {
                from = [
                  { podSelector = { }; }
                  # Traefik (gateway namespace) forwarding HTTPRoutes
                  # attached to the public gateway.
                  {
                    namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "gateway";
                    podSelector.matchLabels."app.kubernetes.io/name" = "traefik";
                  }
                ];
              }
            ];
            egress = (import ./_opencode-egress.nix) ++ [
              { to = [ { podSelector = { }; } ]; }
            ];
          };
        };
      };
    };
  };
}
