"""Post-rollout checks for the OpenCode servers. Never export pod credentials."""

import json
import os
import re

from .kubernetes import Cluster, run


def verify_controller_storage(cluster: Cluster, node: str, spec: dict) -> None:
    ns = f"opencode-{node}"
    name = "controller-data"
    volumes = {v["name"]: v for v in spec["volumes"]}
    (controller,) = spec["containers"]
    mounts = {m["name"]: m for m in controller["volumeMounts"]}
    if (
        volumes["state"]["persistentVolumeClaim"]["claimName"] != name
        or mounts["state"]["mountPath"] != "/data"
        or mounts["state"].get("subPath") != "state"
        or spec.get("initContainers")
        or mounts["state"].get("readOnly")
        or spec["securityContext"].get("fsGroup") != 10554
        or {
            e["name"]: e.get("value")
            for e in controller.get("env", [])
            if e["name"] in ("HOME", "XDG_DATA_HOME")
        }
        != {"HOME": "/data", "XDG_DATA_HOME": "/data"}
    ):
        raise RuntimeError(f"{ns}: unsafe controller storage")
    claim = json.loads(cluster.k("-n", ns, "get", f"pvc/{name}", "-o", "json"))
    if claim["status"]["phase"] != "Bound" or claim["metadata"].get(
        "deletionTimestamp"
    ):
        raise RuntimeError(f"{ns}: controller claim unavailable")
    pv = json.loads(
        cluster.k("get", "pv/" + claim["spec"]["volumeName"], "-o", "json")
    )["spec"]
    affinity = pv["nodeAffinity"]["required"]["nodeSelectorTerms"]
    if (
        pv["claimRef"]["uid"] != claim["metadata"]["uid"]
        or pv["claimRef"]["namespace"] != ns
        or pv["claimRef"]["name"] != name
        or pv["storageClassName"] != "local-persistent"
        or pv["persistentVolumeReclaimPolicy"] != "Retain"
        or "local" not in pv
        or not affinity
        or not all(
            any(
                e["key"] == "kubernetes.io/hostname"
                and e["operator"] == "In"
                and e["values"] == [node]
                for e in term.get("matchExpressions", [])
            )
            for term in affinity
        )
    ):
        raise RuntimeError(f"{ns}: expected a retained node-local controller volume")


def verify_workspace(cluster: Cluster, node: str) -> None:
    """Check the effective identities without accessing Pod credentials."""
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", node):
        raise ValueError("invalid workspace node")
    ns = f"opencode-{node}"
    home = os.environ["K3S_WORKSPACE_HOME"]

    def get(resource: str) -> dict:
        return json.loads(cluster.k("-n", ns, "get", resource, "-o", "json"))

    policies = get("networkpolicies")["items"]
    if len(policies) != 2:
        raise RuntimeError(f"{ns}: unexpected additive network policies")
    for role, port in (("worker", 2222), ("controller", 4096)):
        deployment = get(f"deployment/{role}")["spec"]
        template = deployment["template"]
        spec = template["spec"]
        volumes = spec["volumes"]
        secrets = [v["secret"]["secretName"] for v in volumes if "secret" in v]
        hosts = {v["name"]: v["hostPath"]["path"] for v in volumes if "hostPath" in v}
        if role == "controller":
            verify_controller_storage(cluster, node, spec)
            permitted = set()
        else:
            permitted = {
                f"{home}/Code",
                f"{home}/.config/nix",
                f"{home}/.config/nvim",
                "/var/lib/opencode/direct/home",
            }
        paths = {
            p
            for p in hosts.values()
            if not re.fullmatch(rf"/var/lib/k3s-nix/workloads/{role}/[0-9a-f]+", p)
        }
        (container,) = spec["containers"]
        store = [
            m for m in container["volumeMounts"] if hosts.get(m["name"]) == "/nix/store"
        ]
        security = container["securityContext"]
        if (
            spec["runtimeClassName"] != "kata-qemu"
            or deployment["strategy"]["type"] != "Recreate"
            or deployment["replicas"] != 1
            or spec["nodeSelector"]["kubernetes.io/hostname"] != node
            or any(spec.get(k) for k in ("hostNetwork", "hostPID", "hostIPC"))
            or spec.get("automountServiceAccountToken") is not False
            or secrets != [f"kata-{node}-{role}"]
            or paths != permitted | {"/nix/store"}
            or len(store) != 1
            or store[0]["mountPath"] != "/nix/store"
            or not store[0].get("readOnly")
            or security.get("allowPrivilegeEscalation") is not False
            or not security.get("runAsNonRoot")
            or not security.get("readOnlyRootFilesystem")
            or security.get("privileged")
            or security["capabilities"].get("add")
            or "ALL" not in security["capabilities"]["drop"]
            or spec["securityContext"]["seccompProfile"]["type"] != "RuntimeDefault"
            or spec.get("initContainers")
        ):
            raise RuntimeError(f"{ns}/{role}: unexpected isolation or mounts")
        peer = (
            {"podSelector": {"matchLabels": {"app": "controller"}}}
            if role == "worker"
            else {
                "namespaceSelector": {
                    "matchLabels": {"kubernetes.io/metadata.name": "gateway"}
                },
                "podSelector": {"matchLabels": {"app.kubernetes.io/name": "traefik"}},
            }
        )
        policy = next(p["spec"] for p in policies if p["metadata"]["name"] == role)
        if (
            policy["podSelector"] != {"matchLabels": {"app": role}}
            or set(policy["policyTypes"]) != {"Ingress", "Egress"}
            or policy["ingress"]
            != [{"from": [peer], "ports": [{"port": port, "protocol": "TCP"}]}]
        ):
            raise RuntimeError(f"{ns}/{role}: unexpected network policy")
        tokens = [
            s["serviceAccountToken"]["expirationSeconds"]
            for v in volumes
            for s in v.get("projected", {}).get("sources", [])
            if "serviceAccountToken" in s
        ]
        if tokens != [3600] or spec.get("serviceAccountName") != role:
            raise RuntimeError(f"{ns}/{role}: unexpected API identity")
        verify_access(cluster, ns, role, node)

    route = get("httproute/workspace")
    if not any(
        {"Accepted", "ResolvedRefs"}
        <= {
            c["type"]
            for c in parent["conditions"]
            if c["status"] == "True"
            and c.get("observedGeneration") == route["metadata"]["generation"]
        }
        for parent in route.get("status", {}).get("parents", [])
        if parent["parentRef"]["name"] == "public"
        and parent["parentRef"].get("namespace") == "gateway"
    ):
        raise RuntimeError(f"{ns}: workspace route is not ready")
    hosts = route["spec"]["hostnames"]
    advertised = next(
        e["value"] for e in container["env"] if e["name"] == "WORKSPACE_HOST"
    )
    (rule,) = route["spec"]["rules"]
    (backend,) = rule["backendRefs"]
    if (
        advertised != f"{node}.opencode.vansleen.dev"
        or not hosts
        or hosts[0] != advertised
        or backend["name"] != "controller"
        or backend["port"] != 4096
        or backend.get("namespace", ns) != ns
        or backend.get("group", "") != ""
        or backend.get("kind", "Service") != "Service"
        or backend.get("weight", 1) != 1
        or rule.get("filters")
    ):
        raise RuntimeError(f"{ns}: unexpected workspace routing")
    for host in hosts:
        verify_workspace_host(ns, host)
    print(f"  {ns}: Kata isolation, RBAC and HTTP authentication checks passed")


def verify_workspace_host(ns: str, host: str) -> None:
    if not re.fullmatch(r"[a-z0-9-]+\.opencode\.vansleen\.dev", host):
        raise RuntimeError(f"{ns}: unexpected route host")
    status = run(
        "curl",
        "-q",
        "--noproxy",
        "*",
        "-sS",
        "--max-time",
        "10",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}",
        f"https://{host}/api/session",
    )
    if status != "401":
        raise RuntimeError(f"{host}: expected anonymous 401, received {status}")


def verify_access(cluster: Cluster, ns: str, role: str, node: str) -> None:
    worker = role == "worker"
    for expected, target, verb, group, resource, name in (
        (False, ns, "get", "", "secrets", f"kata-{node}-controller"),
        (False, ns, "create", "", "pods/exec", ""),
        (
            False,
            "opencode-dev",
            "create",
            "rbac.authorization.k8s.io",
            "rolebindings",
            "",
        ),
        (worker, "opencode-dev", "create", "", "pods", ""),
        (True, "opencode-dev", "get", "", "services", ""),
        (worker, "opencode-dev", "create", "", "pods/exec", ""),
        (
            worker,
            "opencode-dev",
            "create",
            "gateway.networking.k8s.io",
            "httproutes",
            "",
        ),
        (worker, "monitoring", "list", "", "pods", ""),
        (
            not worker,
            "opencode",
            "update",
            "apps",
            "deployments/scale",
            f"opencode-browser-{node}",
        ),
        (
            False,
            "opencode",
            "update",
            "apps",
            "deployments/scale",
            "opencode-dev-cleaner",
        ),
        (not worker, "opencode-public", "list", "networking.k8s.io", "ingresses", ""),
        (not worker, "opencode-public", "create", "networking.k8s.io", "ingresses", ""),
        (not worker, "opencode-public", "delete", "networking.k8s.io", "ingresses", ""),
    ):
        kind, _, sub = resource.partition("/")
        review = {
            "apiVersion": "authorization.k8s.io/v1",
            "kind": "SubjectAccessReview",
            "spec": {
                "user": f"system:serviceaccount:{ns}:{role}",
                "groups": [
                    "system:authenticated",
                    "system:serviceaccounts",
                    f"system:serviceaccounts:{ns}",
                ],
                "resourceAttributes": {
                    "namespace": target,
                    "verb": verb,
                    "group": group,
                    "resource": kind,
                    "subresource": sub,
                    "name": name,
                },
            },
        }
        status = json.loads(
            cluster.k(
                "create",
                "--raw",
                "/apis/authorization.k8s.io/v1/subjectaccessreviews",
                "-f",
                "-",
                data=json.dumps(review),
            )
        )["status"]
        if status.get("evaluationError") or status["allowed"] is not expected:
            raise RuntimeError(
                f"{ns}/{role}: {verb} {target}/{resource} {name}: "
                f"expected allowed={expected}, got {status.get('allowed')}, "
                f"evaluation error={bool(status.get('evaluationError'))}"
            )
