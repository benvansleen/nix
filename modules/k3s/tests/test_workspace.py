import json
import unittest
from unittest.mock import Mock

from deployment.opencode import verify_access, verify_controller_storage


class ControllerStorage(unittest.TestCase):
    def setUp(self):
        self.spec = {
            "securityContext": {"fsGroup": 10554},
            "volumes": [
                {
                    "name": "state",
                    "persistentVolumeClaim": {"claimName": "controller-data"},
                }
            ],
            "containers": [
                {
                    "volumeMounts": [
                        {"name": "state", "mountPath": "/data", "subPath": "state"}
                    ],
                    "env": [
                        {"name": name, "value": "/data"}
                        for name in ("HOME", "XDG_DATA_HOME")
                    ],
                }
            ],
        }
        self.claim = {
            "metadata": {"uid": "fixture"},
            "status": {"phase": "Bound"},
            "spec": {"volumeName": "pv-test"},
        }
        self.pv = {
            "claimRef": {"uid": "fixture", "namespace": "opencode-test", "name": "controller-data"},
            "local": {},
            "storageClassName": "local-persistent",
            "persistentVolumeReclaimPolicy": "Retain",
            "nodeAffinity": {
                "required": {
                    "nodeSelectorTerms": [
                        {
                            "matchExpressions": [
                                {
                                    "key": "kubernetes.io/hostname",
                                    "operator": "In",
                                    "values": ["test"],
                                }
                            ]
                        }
                    ]
                }
            },
        }

    def verify(self, node="test"):
        cluster = Mock()
        cluster.k.side_effect = [json.dumps(self.claim), json.dumps({"spec": self.pv})]
        verify_controller_storage(cluster, node, self.spec)

    def test_retained_on_the_right_node(self):
        self.verify()
        with self.assertRaises(RuntimeError):
            self.verify("other")
        self.pv["persistentVolumeReclaimPolicy"] = "Delete"
        with self.assertRaises(RuntimeError):
            self.verify()

    def test_wrong_claim_or_unexpected_init(self):
        self.pv["claimRef"]["uid"] = "stale"
        with self.assertRaisesRegex(RuntimeError, "retained"):
            self.verify()
        self.spec["initContainers"] = [{"name": "unexpected"}]
        with self.assertRaisesRegex(RuntimeError, "unsafe controller storage"):
            self.verify()

    def test_wrong_namespace_or_claim_name(self):
        for key in ("namespace", "name"):
            with self.subTest(key=key):
                original = self.pv["claimRef"][key]
                self.pv["claimRef"][key] = "stale"
                with self.assertRaisesRegex(RuntimeError, "retained"):
                    self.verify()
                self.pv["claimRef"][key] = original

    def test_wrong_data_root(self):
        self.spec["containers"][0]["env"][1]["value"] = "/tmp"
        with self.assertRaisesRegex(RuntimeError, "unsafe controller storage"):
            self.verify()


class WorkspaceAccess(unittest.TestCase):
    def check(self, role, *, extra=None, missing=None, error=False):
        def review(*args, data):
            spec = json.loads(data)["spec"]
            self.assertEqual(
                spec["user"], f"system:serviceaccount:opencode-test:{role}"
            )
            target = spec["resourceAttributes"]
            namespace = target["namespace"]
            resource = target["resource"]
            if namespace == "opencode-dev" and resource == "services":
                allowed = target["verb"] == "get"
            elif role == "worker":
                allowed = (
                    namespace == "opencode-dev" and resource in ("pods", "httproutes")
                ) or (namespace == "monitoring" and resource == "pods")
            else:
                allowed = (
                    resource == "deployments"
                    and target["subresource"] == "scale"
                    and target["name"] == "opencode-browser-test"
                ) or (namespace == "opencode-public" and resource == "ingresses")
            return json.dumps(
                {
                    "status": {
                        "allowed": (allowed and resource != missing)
                        or resource == extra,
                        "evaluationError": "unknown" if error else "",
                    }
                }
            )

        verify_access(Mock(k=review), "opencode-test", role, "test")

    def test_split(self):
        self.check("worker")
        self.check("controller")

    def test_missing_preview_grants(self):
        for resource in ("services", "ingresses"):
            with (
                self.subTest(resource=resource),
                self.assertRaisesRegex(
                    RuntimeError, "expected allowed=True, got False"
                ),
            ):
                self.check("controller", missing=resource)

    def test_unexpected_grants(self):
        for role, resource in (
            ("worker", "ingresses"),
            ("worker", "secrets"),
            ("controller", "pods"),
            ("controller", "rolebindings"),
        ):
            with (
                self.subTest(role=role, resource=resource),
                self.assertRaises(RuntimeError),
            ):
                self.check(role, extra=resource)

    def test_review_failure_is_not_a_denial(self):
        with self.assertRaises(RuntimeError):
            self.check("worker", error=True)
