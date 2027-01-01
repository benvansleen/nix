import runpy
import unittest
from pathlib import Path

cleanup = runpy.run_path(
    str(Path(__file__).resolve().parents[2] / "kubernetes/opencode/scripts/cleanup.py")
)


class CleanupTest(unittest.TestCase):
    def test_null_metadata_lists_do_not_stop_the_sweep(self):
        visited = []

        def request(method, path):
            self.assertEqual(method, "GET")
            visited.append(path)
            return None

        cleanup["sweep"](86400, request)
        self.assertEqual(len(visited), sum(map(len, cleanup["RESOURCES"].values())))

    def test_expiry(self):
        expired = cleanup["expired"]
        meta = {"name": "test", "creationTimestamp": "1970-01-01T00:00:00Z"}
        self.assertFalse(expired("persistentvolumeclaims", meta, 86399))
        self.assertTrue(expired("persistentvolumeclaims", meta, 86400))
        self.assertFalse(expired("httproutes", meta, 86399))
        self.assertTrue(expired("httproutes", meta, 86400))
        self.assertFalse(
            expired("configmaps", dict(meta, name="kube-root-ca.crt"), 86400)
        )
        self.assertFalse(
            expired("pods", dict(meta, ownerReferences=[{"controller": True}]), 86400)
        )
        self.assertFalse(expired("pods", dict(meta, deletionTimestamp="now"), 86400))

    def test_delete_is_namespaced_and_bound_to_original_uid(self):
        def request(method, path, body=None):
            self.assertIn("/namespaces/opencode-dev/", path)
            if method == "GET":
                return [
                    {
                        "metadata": {
                            "name": "test",
                            "uid": "original",
                            "creationTimestamp": "1970-01-01T00:00:00Z",
                        }
                    }
                ]
            self.assertEqual(method, "DELETE")
            self.assertEqual(body, {"preconditions": {"uid": "original"}})
            deleted.append(path)

        deleted = []
        cleanup["sweep"](86400, request)
        self.assertIn(
            "/apis/gateway.networking.k8s.io/v1/namespaces/opencode-dev/httproutes/test",
            deleted,
        )
        self.assertIn(
            "/api/v1/namespaces/opencode-dev/persistentvolumeclaims/test", deleted
        )
        self.assertIn("/apis/apps/v1/namespaces/opencode-dev/deployments/test", deleted)
