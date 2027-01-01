"""Expire disposable development resources, including their PVCs, after 24h."""

import json
import os
import ssl
import time
from datetime import datetime
from http.client import HTTPSConnection
from pathlib import Path

IDENTITY = Path("/var/run/secrets/kubernetes.io/serviceaccount")
NAMESPACE = "opencode-dev"
RESOURCES = {
    "apis/gateway.networking.k8s.io/v1": ("httproutes",),
    "apis/apps/v1": ("deployments", "statefulsets"),
    "apis/batch/v1": ("jobs",),
    "api/v1": ("pods", "services", "configmaps", "secrets", "persistentvolumeclaims"),
}


def request(method, path, body=None):
    conn = HTTPSConnection(
        os.environ["KUBERNETES_SERVICE_HOST"],
        int(os.environ["KUBERNETES_SERVICE_PORT"]),
        context=ssl.create_default_context(cafile=str(IDENTITY / "ca.crt")),
        timeout=15,
    )
    headers = {"Authorization": "Bearer " + (IDENTITY / "token").read_text().strip()}
    if method == "GET":
        # Especially for Secrets: fetch only metadata.
        headers["Accept"] = (
            "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1"
        )
    else:
        headers["Content-Type"] = "application/json"
    try:
        conn.request(method, path, json.dumps(body) if body else None, headers)
        response = conn.getresponse()
        if method == "DELETE" and response.status in (200, 202, 404, 409):
            return
        if response.status != 200:
            raise RuntimeError(f"{method} {path}: HTTP {response.status}")
        return json.load(response)["items"]
    finally:
        conn.close()


def expired(kind, meta, now):
    if kind == "configmaps" and meta["name"] == "kube-root-ca.crt":
        return False
    if meta.get("deletionTimestamp"):
        return False
    if kind == "pods" and any(
        r.get("controller") for r in meta.get("ownerReferences", [])
    ):
        return False
    return now - datetime.fromisoformat(meta["creationTimestamp"]).timestamp() >= 86400


def sweep(now, api_request=request):
    for api, resources in RESOURCES.items():
        for kind in resources:
            path = f"/{api}/namespaces/{NAMESPACE}/{kind}"
            try:
                # Kubernetes can encode an empty PartialObjectMetadataList as items: null.
                for item in api_request("GET", path) or []:
                    meta = item["metadata"]
                    if expired(kind, meta, now):
                        # A newly created replacement can have the same name.
                        api_request(
                            "DELETE",
                            f"{path}/{meta['name']}",
                            {"preconditions": {"uid": meta["uid"]}},
                        )
            except (OSError, RuntimeError) as error:
                print(f"Cleanup failed for {kind}: {error}", flush=True)


if __name__ == "__main__":
    while True:
        sweep(time.time())
        time.sleep(900)
