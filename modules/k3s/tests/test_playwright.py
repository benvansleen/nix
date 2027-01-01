import io
import json
import runpy
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch

from deployment.domain import Policy
from deployment.rollout import complete

bridge = runpy.run_path(
    str(Path(__file__).resolve().parents[2] / "kubernetes/opencode/scripts/playwright.py")
)


class BrowserTest(unittest.TestCase):
    def test_zero_replicas_with_omitted_status_counts(self):
        controller = {
            "metadata": {"generation": 3},
            "spec": {"template": {"spec": {}}},
            "status": {"observedGeneration": 3},
        }
        policy = Policy((), (), replicas=0)
        self.assertTrue(complete(controller, policy, {"desktop"}, [], {}))
        controller["status"]["replicas"] = 1
        self.assertFalse(complete(controller, policy, {"desktop"}, [], {}))

    def test_discovery_stays_offline(self):
        messages = [
            bridge["rpc"]("initialize", bridge["INIT"], 1),
            bridge["rpc"]("notifications/initialized", {}),
            bridge["rpc"]("tools/list", {}, 2),
            bridge["rpc"]("tools/call", {"name": "unknown"}, 3),
        ]
        request = io.StringIO("".join(json.dumps(m) + "\n" for m in messages))
        output = io.StringIO()
        with (
            patch("sys.stdin", request),
            patch("sys.stdout", output),
            patch("subprocess.run") as run,
        ):
            bridge["serve"]("localhost:1", [bridge["POWER_OFF"]])
        run.assert_not_called()
        replies = [json.loads(line) for line in output.getvalue().splitlines()]
        self.assertEqual(replies[1]["result"]["tools"], [bridge["POWER_OFF"]])
        self.assertIn("error", replies[2])

    def test_lazy_session_and_explicit_stop(self):
        browser = bridge["Browser"]("localhost:1")
        scale = Mock()

        def send(msg):
            if msg["method"] == "initialize":
                browser.session = "test"
            return {"result": {"content": []}}

        with (
            patch.dict(browser.call.__globals__, scale=scale),
            patch.object(browser, "send", side_effect=send),
        ):
            for name in ("browser_navigate", "browser_snapshot", "browser_power_off"):
                browser.call(bridge["rpc"]("tools/call", {"name": name}, 2))
        self.assertEqual(scale.call_args_list, [call(1), call(0)])
        self.assertIsNone(browser.session)
