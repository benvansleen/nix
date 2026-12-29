import json
import socket
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from client import exchange
from deployment import helper


class SocketTests(unittest.TestCase):
    def test_systemd_stream(self):
        # Pass an accepted socket as stdin/stdout, as Accept=yes does.
        script = """
from pathlib import Path
import sys
from deployment import helper
helper.DATA = Path(sys.argv[1])
helper.PUBLIC = helper.DATA / 'workloads'
helper.ROOT = helper.DATA / 'roots'
helper.serve(True)
"""
        desired = {"deployments": {}, "mounted": [], "cleanup": False}
        with (
            tempfile.TemporaryDirectory() as tmp,
            socket.socket(socket.AF_UNIX) as sock,
        ):
            path = str(Path(tmp) / "node.sock")
            sock.bind(path)
            sock.listen()
            sock.settimeout(5)
            for action, expected in (
                ("inspect", {"missing": [], "valid": []}),
                ("reconcile", []),
                ("apply", None),
            ):
                raw = json.dumps({"action": action, "desired": desired}).encode()
                with ThreadPoolExecutor(1) as pool:
                    reply = pool.submit(exchange, path, raw)
                    with sock.accept()[0] as conn:
                        result = subprocess.run(
                            [sys.executable, "-B", "-c", script, tmp],
                            check=False,
                            stdin=conn,
                            stdout=conn,
                            stderr=subprocess.PIPE,
                            timeout=5,
                        )
                    if expected is None:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(b"unsupported operation", result.stderr)
                        with self.assertRaises(ValueError):
                            reply.result()
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(json.loads(reply.result()), expected)

    def test_no_apply_even_with_a_pinned_path(self):
        request = {
            "action": "apply",
            "id": "a" * 64,
            "apply": "/nix/store/" + "a" * 32 + "-k3s-apply",
        }
        with (
            patch("os.execv") as execute,
            patch("os.readlink", return_value=request["apply"]),
        ):
            for server in (False, True):
                with self.assertRaises(ValueError):
                    helper.handle(request, server)
            execute.assert_not_called()
