import unittest
from unittest.mock import patch

import apply


class ApplyTests(unittest.TestCase):
    def setUp(self):
        self.path = "/nix/store/" + "b" * 32 + "-k3s-apply"
        self.req = {
            "action": "apply",
            "id": "a" * 64,
            "apply": self.path,
            "cluster": "uid",
        }
        self.uid = self.enterContext(patch("apply.os.geteuid", return_value=1002))
        self.user = self.enterContext(patch("apply.pwd.getpwuid")).return_value
        self.user.pw_name = "ben"
        self.cluster = self.enterContext(
            patch("apply.subprocess.check_output", return_value="uid")
        )
        self.pin = self.enterContext(patch("apply.os.readlink", return_value=self.path))
        self.execute = self.enterContext(patch("apply.os.execv"))

    def test_preflight_and_apply(self):
        apply.launch({"action": "check", "cluster": "uid"})
        self.pin.assert_not_called()
        self.execute.assert_not_called()
        apply.launch(self.req)
        self.assertEqual(self.cluster.call_count, 2)
        self.pin.assert_called_once_with(apply.PINS / self.req["id"])
        self.execute.assert_called_once_with(self.path, [self.path])

    def test_reject_root_and_other_users(self):
        for uid, name in [(0, "root"), (1001, "other")]:
            self.uid.return_value = uid
            self.user.pw_name = name
            with self.assertRaises(PermissionError):
                apply.launch(self.req)
        self.cluster.assert_not_called()
        self.execute.assert_not_called()

    def test_reject_wrong_cluster_or_pin(self):
        for action in ("check", "apply"):
            with self.assertRaises(RuntimeError):
                apply.launch(self.req | {"action": action, "cluster": "other"})
        self.pin.assert_not_called()
        for fields in ({"id": "../"}, {"apply": "other"}, {"action": "reconcile"}):
            with self.assertRaises(ValueError):
                apply.launch(self.req | fields)
        self.pin.return_value = "/tmp/k3s-apply"
        with self.assertRaises(ValueError):
            apply.launch(self.req | {"apply": self.pin.return_value})
        self.execute.assert_not_called()
