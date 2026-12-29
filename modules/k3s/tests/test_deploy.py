import contextlib
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import Mock, patch

from deploy import main
from deploy import parse as parse_cli
from deployment import helper, nix
from deployment.codec import decode, encode
from deployment.domain import (
    Applying,
    Entry,
    Plan,
    Policy,
    Runtime,
    State,
    Switch,
    Verifying,
)
from deployment.helper import link
from deployment.nix import preflight as build
from deployment.nodes import (
    Inspection,
    Production,
    desired_node,
    eligible,
)
from deployment.orchestration import execute
from deployment.rollout import candidate_pods, complete, daemon_candidates, verify
from deployment.transitions import Activate, Reconcile, Status, checks, decide


def parse(argv):
    return parse_cli(argv)[0]


class Memory:
    def __init__(self):
        self.state = State(None)
        self.failure = None
        self.roles = ["server", "agent"]
        self.calls = []

    def load(self):
        return decode(encode(self.state))

    def save(self, state):
        self.state = decode(encode(state))
        if not state.pending and self.failure == "commit":
            raise OSError("response lost")

    def participants(self):
        return tuple(self.roles)

    def check_images(self, plan, roles):
        if self.failure == "images":
            raise RuntimeError("image unavailable")

    def stage(self, role, plan):
        self.calls.append(role)
        if self.failure == role:
            raise OSError("stage failed")
        if self.failure == "offline":
            self.roles = ("server",)

    def apply(self, plan):
        self.calls.append("apply")
        if self.failure == "apply":
            raise OSError("apply interrupted")

    def gate(self, plan, roles):
        if self.failure == "gate":
            raise RuntimeError("missing label")

    def verify(self, plan, roles):
        if self.failure == "verify":
            raise TimeoutError()

    def reconcile(self, state, roles):
        self.calls.append("reconcile")


class Tests(unittest.TestCase):
    def setUp(self):
        self.lab = Memory()
        self.enterContext(contextlib.redirect_stdout(io.StringIO()))
        self.enterContext(contextlib.redirect_stderr(io.StringIO()))

    def go(self, command, version="A", fail=None):
        plan = Plan(
            {"server": Runtime("bundle", {}), "agent": Runtime("agent", {})},
            {"dns": Policy((), ("server",), required=True)},
            "image",
            version,
            "env",
            "decl",
            (),
        )
        self.lab.failure = fail
        execute(self.lab, parse(command.split()), (plan, version))
        return self.lab.state

    def test_image_failure_precedes_checkpoint_and_transfers(self):
        with self.assertRaisesRegex(RuntimeError, "image unavailable"):
            self.go("test", fail="images")
        self.assertIsNone(self.lab.state.pending)
        self.assertEqual(self.lab.calls, [])

    def test_node_images_and_legacy_fallback(self):
        state = self.go("switch")
        plan = state.active.plan
        legacy = encode(state).replace(',"images":[]', "")
        self.assertEqual(decode(legacy).active.plan.id, plan.id)
        self.assertEqual(plan.required_images("server"), ("image",))
        runtime = replace(plan.runtime["agent"], images=("helper", "image"))
        new = replace(plan, runtime={**plan.runtime, "agent": runtime})
        self.assertNotEqual(new.id, plan.id)
        backend = Mock()
        backend.unavailable_images.side_effect = [[], ["helper"]]
        with self.assertRaisesRegex(RuntimeError, "agent: helper"):
            Production.check_images(backend, new, ("server", "agent"))
        backend.unavailable_images.assert_called_with("agent", ("helper", "image"))

    def test_inventory_distinguishes_empty_from_legacy(self):
        backend = Mock()
        for tags, missing in [((), ["helper", "image"]), (("image",), ["helper"])]:
            backend.inspect.return_value = Inspection((), (), tags)
            self.assertEqual(
                Production.unavailable_images(backend, "pi", ("helper", "image")),
                missing,
            )
        self.assertEqual(backend.inspect.call_count, 2)

    def test_image_inspection_continues_after_failed_reference(self):
        backend = Mock()
        backend.inspect.side_effect = [
            Inspection((), ()),
            subprocess.CalledProcessError(1, "inspect"),
            Inspection((), ()),
        ]
        self.assertEqual(
            Production.unavailable_images(backend, "pi", ("helper", "image")),
            ["helper"],
        )
        backend.inspect.assert_called_with("pi", helper.Desired({}), "image")

    def test_args(self):
        for argv in [
            [],
            ["rollback", "--previous", "3"],
            ["switch", "--generations-to-keep", "0"],
        ]:
            with self.assertRaises(SystemExit):
                parse(argv)

    def test_rom_selection(self):
        with patch("sys.stderr.isatty", return_value=True):
            for cmd in ["switch", "test", "resume", "diff", "rollback"]:
                self.assertTrue(parse_cli([cmd])[1])
                self.assertFalse(parse_cli([cmd, "--no-rom"])[1])
                self.assertFalse(parse_cli(["--no-rom", cmd])[1])
        with patch("sys.stderr.isatty", return_value=False):
            self.assertFalse(parse_cli(["switch"])[1])

    def test_rom_progress_preserves_build_output_and_status(self):
        with (
            tempfile.TemporaryDirectory() as directory,
            patch.dict(os.environ, PATH=directory),
        ):
            root = Path(directory)
            for name, script in {
                "nix": """
import sys
assert sys.argv[1:] == ["--log-format", "internal-json", "build", "--no-link",
                        "--print-out-paths", "--no-update-lock-file", ".#probe"]
print("progress", file=sys.stderr)
print("/nix/store/result")
""",
                "rom": """
import pathlib, sys
pathlib.Path(__file__).with_name("received").write_text(sys.stdin.read())
""",
            }.items():
                path = root / name
                path.write_text(f"#!{sys.executable}\n" + script)
                path.chmod(0o755)
            self.assertEqual(nix.build(".#probe", True), "/nix/store/result")
            self.assertEqual((root / "received").read_text(), "progress\n")
            (root / "nix").write_text(f"#!{sys.executable}\nraise SystemExit(17)\n")
            with self.assertRaises(subprocess.CalledProcessError) as exc:
                nix.build(".#probe", True)
            self.assertEqual(exc.exception.returncode, 17)

    def test_diff_before_helper_installation(self):
        with (
            patch("sys.argv", ["deploy", "diff", "--no-rom"]),
            patch("deploy.Production") as production,
            patch("deploy.run", return_value="my context"),
            patch("deploy.build") as build_preview,
            patch("deploy.sp.run") as preview,
        ):
            for rc, expected in [(0, 0), (1, 1), (2, 2), (-9, 2)]:
                build_preview.return_value = "/nix/store/preview"
                preview.return_value.returncode = rc
                with self.assertRaises(SystemExit) as exit_code:
                    main()
                self.assertEqual(exit_code.exception.code, expected)
                build_preview.assert_called_with(".#k3s-diff", False)
                preview.assert_called_with(
                    ["/nix/store/preview", "my context"], check=False
                )
            preview.reset_mock()
            build_preview.side_effect = subprocess.CalledProcessError(1, "nix")
            with self.assertRaises(SystemExit) as failed:
                main()
            self.assertEqual(failed.exception.code, 2)
            preview.assert_not_called()
            production.assert_not_called()

    def test_helper_rejects_unsafe_paths(self):
        for pattern, value in [
            (helper.ID, "../"),
            (helper.NAME, "a/b"),
            (helper.REV, "../bin"),
            (helper.STORE, "/nix/store/" + 32 * "a" + "-ok/../../bad"),
        ]:
            with self.assertRaises(ValueError):
                helper.checked(pattern, value)

    def test_root_before_verification_and_prune(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            bundle = root / "bundle"
            bundle.mkdir()
            entry = root / "entry"
            entry.mkdir()
            (entry / "run").symlink_to("/bin/sh")
            (bundle / "store-paths").write_text(str(entry) + "\n")
            self.enterContext(patch.object(helper, "PUBLIC", root / "published"))
            self.enterContext(patch.object(helper, "ROOT", root / "roots"))
            self.enterContext(patch.object(helper, "STORE", r".+/entry"))
            reg = self.enterContext(patch.object(helper, "closure", return_value=set()))
            with self.assertRaises(RuntimeError):
                helper.stage("one", str(bundle), {"web/abc": str(entry)}, None)
            self.assertTrue((helper.ROOT / "workloads/web/abc").is_symlink())
            self.assertFalse((helper.PUBLIC / "web/abc").is_symlink())
            reg.return_value = {str(entry)}
            helper.stage("one", str(bundle), {"web/abc": str(entry)}, None)
            helper.prune({"two"}, {"web/abc"})
            self.assertTrue(helper.valid(Path("web/abc")))
            helper.prune({"two"}, set())
            self.assertFalse((helper.PUBLIC / "web/abc").is_symlink())
            self.assertFalse((helper.ROOT / "workloads/web/abc").is_symlink())

    def test_helper_transport(self):
        b = Mock(
            hostname="desktop",
            server="desktop.example",
            nodes={"desktop", "desktop.example"},
        )
        helper_cmd = ["/run/current-system/sw/bin/k3s-nix-client"]
        for action in ("inspect", "reconcile"):
            Production.helper(b, "desktop", action)
            b.guarded.assert_called_with(
                helper_cmd,
                json.dumps({"action": action}),
                120,
            )
        Production.helper(b, "desktop.example", "inspect")
        b.guarded.assert_called_with(
            [
                "ssh",
                "-oBatchMode=yes",
                "-oConnectTimeout=10",
                "ben@desktop.example",
                *helper_cmd,
            ],
            json.dumps({"action": "inspect"}),
            120,
        )
        with self.assertRaises(ValueError):
            Production.helper(b, "unknown", "inspect")
        for action in ("check", "apply"):
            with self.assertRaises(ValueError):
                Production.helper(b, "desktop", action)
            Production.helper(b, b.server, action, cluster="uid")
            argv, payload, timeout = b.guarded.call_args.args
            self.assertEqual(
                argv[-2:],
                ["ben@desktop.example", "/run/current-system/sw/bin/k3s-nix-apply"],
            )
            self.assertEqual(json.loads(payload), {"action": action, "cluster": "uid"})
            self.assertEqual(timeout, 900 if action == "apply" else 120)
        b.hostname = b.server
        Production.helper(b, b.server, "apply")
        self.assertEqual(
            b.guarded.call_args.args[0], ["/run/current-system/sw/bin/k3s-nix-apply"]
        )

    def test_local_restore_without_copy(self):
        b = Mock(hostname="desktop")
        b.k.return_value = json.dumps({"metadata": {"labels": {}}})
        b.inspect.return_value = Inspection(("bundle",), ())
        b.helper.return_value = "[]"
        desired = helper.Desired({"rev": helper.Bundle("bundle", {}, None)})
        with patch("deployment.nodes.sp.run", return_value=Mock(returncode=1)):
            Production.sync(b, "desktop", desired)
        b.restore.assert_called_once_with("rev")
        b.guarded.assert_not_called()
        b.helper.assert_called_once()
        self.assertEqual(b.helper.call_args.args, ("desktop", "reconcile"))

    def test_delivery_retries_before_label(self):
        plan = Plan(
            {"pi": Runtime("bundle", {"web": Entry("path", "abc")})},
            {},
            "img",
            "apply",
            "env",
            "decl",
            (),
            server="pi",
        )
        b = Mock(server="pi", hostname="desktop", rom=False)
        b.k.return_value = json.dumps({"metadata": {"labels": {}}})
        desired = desired_node(State(None), "pi", "pi", plan)
        fail = subprocess.CalledProcessError(1, "reconcile")
        b.inspect.side_effect = [
            Inspection((), ()),
            Inspection(("bundle", "apply"), ()),
        ]
        b.helper.side_effect = [fail, fail]
        with (
            patch("deployment.nodes.sp.run", return_value=Mock(returncode=0)),
            self.assertRaises(subprocess.CalledProcessError),
        ):
            Production.sync(b, "pi", desired, plan)
        b.guarded.assert_called_once_with(
            ["nix", "copy", "--to", "ssh://ben@pi", "apply", "bundle"],
            timeout=1800,
            stderr=None,
        )
        self.assertEqual(b.k.call_count, 1)
        b.inspect.side_effect = None
        b.inspect.return_value = Inspection((), ("web/abc",))
        b.helper.side_effect = ['["web/abc"]']
        Production.sync(b, "pi", desired, plan)
        b.k.assert_called_with(
            "label", "node", "pi", "--overwrite", "workloads.vansleen.dev/web-abc=true"
        )

    def test_audit_preserves_good_label(self):
        b = Mock()
        b.k.return_value = json.dumps(
            {
                "metadata": {
                    "labels": {
                        "workloads.vansleen.dev/web-abc": "true",
                        "workloads.vansleen.dev/other-def": "true",
                    }
                }
            }
        )
        b.inspect.return_value = Inspection((), ("web/abc",))
        b.helper.return_value = '["web/abc"]'
        Production.sync(b, "pi", helper.Desired({}))
        self.assertEqual(b.k.call_count, 2)
        b.k.assert_called_with(
            "label", "node", "pi", "workloads.vansleen.dev/other-def-"
        )

    def test_terminating_mount(self):
        state = self.go("switch")
        pod = {
            "metadata": {"deletionTimestamp": "now"},
            "spec": {
                "nodeName": "agent",
                "volumes": [
                    {"hostPath": {"path": "/var/lib/k3s-nix/workloads/old/abc"}}
                ],
            },
        }
        desired = desired_node(state, "agent", "server", pods=[pod])
        self.assertEqual(desired.mounted, ("old/abc",))
        self.assertIsNone(desired.deployments[state.current].apply)
        with patch.object(helper, "prune") as prune:
            helper.reconcile(desired, None)
            prune.assert_called_once_with({state.current}, {"old/abc"})

    def test_policy_snapshot(self):
        state = self.go("switch")
        plan = replace(
            state.active.plan,
            policy={"dns": Policy((), ("server",), verificationTimeoutSeconds=600)},
        )
        self.assertEqual(plan.id, state.current)
        self.lab.failure = "verify"
        with self.assertRaises(TimeoutError):
            execute(self.lab, parse(["test"]), (plan, "new-dirty"))
        self.assertEqual(self.lab.state.active, state.active)
        self.assertEqual(self.lab.state.pending.attempt.plan, plan)
        self.assertEqual(self.go("abort-pending"), state)
        execute(self.lab, parse(["switch"]), (plan, "new"))
        self.assertEqual(self.lab.state.generations, state.generations)
        self.assertEqual(self.lab.state.active.plan, plan)
        self.assertEqual(self.go("rollback").active, state.active)

    def test_pure_decisions(self):
        state = self.go("switch")
        self.assertIsInstance(decide(state, parse(["resume"]), ("server",)), Reconcile)
        self.assertIsInstance(decide(state, parse(["status"]), ()), Status)
        decision = decide(state, parse(["rollback"]), ("server",))
        self.assertIsInstance(decision, Activate)
        with self.assertRaises(RuntimeError):
            decide(decision.state, parse(["rollback"]), ("server",))

    def test_read_only_status(self):
        backend = Mock()
        backend.load.return_value = State(None)
        execute(backend, parse(["status"]))
        backend.status.assert_called_once()
        backend.participants.assert_not_called()
        backend.save.assert_not_called()

    def test_status_inspects_without_repair(self):
        b = Mock(
            state=self.go("switch"),
            nodes={"server": "server", "agent": "agent"},
            server="server",
        )
        b.get.return_value = {"spec": {"holderIdentity": "holder"}}
        b.unavailable_images.return_value = ["image"]
        b.k.return_value = json.dumps(
            {
                "items": [
                    {
                        "metadata": {"name": "server", "labels": {}},
                        "status": {"conditions": [{"type": "Ready", "status": "True"}]},
                    }
                ]
            }
        )
        b.inspect.return_value = Inspection((), ())
        with contextlib.redirect_stdout(io.StringIO()) as out:
            Production.status(b)
        self.assertIn("Lease holder: holder", out.getvalue())
        self.assertIn("Missing or unverifiable images: image", out.getvalue())
        b.k.assert_called_once_with("get", "nodes", "-o", "json")
        b.inspect.assert_called_once()
        b.sync.assert_not_called()

    def test_batched_rollout_and_timeout(self):
        cluster = Mock()
        items = [{"kind": "Node", "metadata": {"name": "server", "labels": {}}}]
        policies = {}

        def owned(name, owner):
            return {
                "namespace": "ns",
                "name": name,
                "uid": name,
                "generation": 1,
                "annotations": {"deployment.kubernetes.io/revision": "1"},
                "ownerReferences": [{"controller": True, "uid": owner}],
            }

        for name in ("one", "two"):
            policies["ns/" + name] = Policy(
                (), ("server",), verificationTimeoutSeconds=10 if name == "two" else 300
            )
            items.extend(
                [
                    {
                        "kind": "Deployment",
                        "metadata": owned(name, None),
                        "spec": {"template": {"spec": {"nodeSelector": {}}}},
                        "status": {
                            "observedGeneration": 1,
                            "replicas": 1,
                            "updatedReplicas": 1,
                            "readyReplicas": 1,
                            "availableReplicas": 1,
                        },
                    },
                    {
                        "kind": "ReplicaSet",
                        "metadata": owned(name + "-rs", name),
                        "spec": {"replicas": 1},
                    },
                    {
                        "kind": "Pod",
                        "metadata": owned(name + "-pod", name + "-rs"),
                        "spec": {"nodeName": "server"},
                        "status": {"conditions": [{"type": "Ready", "status": "True"}]},
                    },
                ]
            )
        plan = Plan(
            {"server": Runtime("bundle", {})},
            policies,
            "pause",
            "app",
            "env",
            "decl",
            (),
        )
        cluster.k.return_value = json.dumps({"items": items})
        verify(cluster, plan, ("server",))
        self.assertEqual(cluster.k.call_count, 1)
        items[-1]["status"] = {
            "containerStatuses": [
                {
                    "name": "web",
                    "ready": False,
                    "state": {"waiting": {"reason": "CrashLoopBackOff"}},
                    "lastState": {"terminated": {"exitCode": 1}},
                }
            ]
        }
        cluster.k.return_value = json.dumps({"items": items})
        with (
            patch("deployment.rollout.time.monotonic", side_effect=[0, 11, 11]),
            self.assertRaisesRegex(
                TimeoutError, "(?s)ns/two.*10s.*CrashLoopBackOff.*exit 1"
            ),
        ):
            verify(cluster, plan, ("server",))

    def test_daemon_history(self):
        key = "controller-revision-hash"
        obj = {"metadata": {"uid": "ds"}, "spec": {"template": {"spec": {"x": 2}}}}
        rev = {
            "metadata": {
                "labels": {key: "new"},
                "ownerReferences": [{"controller": True, "uid": "ds"}],
            },
            "data": {"spec": {"template": {"$patch": "replace", "spec": {"x": 2}}}},
        }
        pods = [{"metadata": {"labels": {key: k}}} for k in ("old", "new")]
        self.assertEqual(daemon_candidates(obj, pods, [rev]), pods[1:])
        obj["spec"]["template"]["spec"]["x"] = 3
        self.assertEqual(daemon_candidates(obj, pods, [rev]), [])

    def test_recorded_verifying(self):
        with self.assertRaises(OSError):
            self.go("switch", fail="apply")
        raw = json.loads(encode(self.lab.state))
        self.assertEqual(raw["schema"], 2)
        raw["pending"]["phase"] = "verifying"
        state = decode(json.dumps(raw))
        self.assertIsInstance(state.pending, Verifying)
        self.assertIsInstance(state.pending.attempt.operation, Switch)
        self.lab.state = state
        self.assertEqual(self.go("resume").stable, 1)

    def test_malformed_state(self):
        with self.assertRaises(OSError):
            self.go("switch", fail="apply")
        raw = json.loads(encode(self.lab.state))
        a = raw["pending"]["attempt"]
        for target, key, value in [
            (raw, "schema", 1),
            (raw["pending"], "phase", "verified"),
            (a, "roles", ["agent"]),
            (a["plan"], "apply", "changed"),
            (a["operation"], "op", "unknown"),
            (a["operation"], "git", "abc-dirty"),
            (a["operation"], "keep", 0),
            (a["operation"], "number", 1),
        ]:
            with (
                self.subTest(key=key),
                patch.dict(target, {key: value}),
                self.assertRaises(ValueError),
            ):
                decode(json.dumps(raw))

    def test_immutable_snapshot(self):
        state = self.go("switch")
        with self.assertRaises(TypeError):
            state.records[state.current] = None
        with self.assertRaises(TypeError):
            state.records[state.current].policy["dns"] = None
        with self.assertRaises(AttributeError):
            state.stable = 2
        self.go("switch", "B")
        self.assertEqual(state.stable, 1)

    def test_invalid_committed_history(self):
        raw = json.loads(encode(self.go("switch")))
        for key, value in [("history", []), ("stable", 42), ("active", None)]:
            with self.assertRaises(ValueError):
                decode(json.dumps(raw | {key: value}))

    def test_apply_summary(self):
        backend = Mock(server="pi")
        backend.helper.return_value = "deployment/a unchanged\ndeployment/b unchanged\nservice/c pruned\nwarning: review"
        with contextlib.redirect_stdout(io.StringIO()) as out:
            Production.apply(backend, self.go("switch").active.plan)
        self.assertIn("2 unchanged, 1 pruned", out.getvalue())
        self.assertIn("warning: review", out.getvalue())

    def test_terminal_interrupt_during_apply(self):
        # Deliver a terminal-style signal to an isolated process group. The
        # real guarded child must survive the first signal to return success.
        for forced in (False, True):
            script = f"from tests.test_deploy import Tests; Tests().exercise_interrupt({forced})"
            result = subprocess.run(
                [sys.executable, "-B", "-c", script],
                check=False,
                start_new_session=True,
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Ctrl-C again", result.stderr)
            self.assertIn("manifest application", result.stderr)
            self.assertIn("abort-pending", result.stderr)

    def exercise_interrupt(self, forced):
        self.lab = Memory()
        backend = Production.__new__(Production)
        backend.lost = threading.Event()

        def apply(plan):
            code = 'import os, signal; os.killpg(os.getppid(), signal.SIGINT); print("done")'
            self.assertEqual(backend.guarded([sys.executable, "-c", code]), "done")
            if forced:
                signal.raise_signal(signal.SIGINT)

        self.lab.apply = apply
        previous = signal.getsignal(signal.SIGINT)
        with (
            patch("deploy.dispatch", lambda args, rom: self.go("switch")),
            patch("sys.argv", ["deploy", "switch"]),
            self.assertRaises(SystemExit) as exc,
        ):
            main()
        self.assertEqual(exc.exception.code, 130)
        self.assertEqual(signal.getsignal(signal.SIGINT), previous)
        self.assertIsInstance(self.lab.state.pending, Applying if forced else Verifying)
        self.assertIsNone(self.lab.state.current)

    def test_interrupt_verification(self):
        with (
            patch.object(self.lab, "verify", side_effect=KeyboardInterrupt),
            self.assertRaisesRegex(KeyboardInterrupt, "rollout verification"),
        ):
            self.go("switch")
        self.assertIsInstance(self.lab.state.pending, Verifying)
        self.assertEqual(self.go("resume").stable, 1)

    def test_first_failure_then_test(self):
        with self.assertRaises(TimeoutError):
            self.go("test", fail="verify")
        self.assertIsNone(self.go("test", "B").stable)
        with self.assertRaises(ValueError):
            self.go("rollback")
        self.assertIsNone(self.go("switch", "B").previous)
        self.assertEqual(self.lab.state.stable, 1)

    def test_generations(self):
        for i in range(1, 12):
            s = self.go("switch", str(i))
        self.assertEqual([x.number for x in s.generations], list(range(2, 12)))
        self.assertEqual(len(s.records), 10)
        with self.assertRaises(ValueError):
            self.go("rollback 1")
        self.go("rollback 7")
        self.go("test", "temp")
        self.assertEqual(self.go("rollback").current, s.generation(7).id)
        self.assertEqual(self.go("switch", "7").stable, 7)
        self.assertEqual(self.go("switch", "new").stable, 12)

    def test_small_retention(self):
        for v in "ABC":
            self.go("switch --generations-to-keep 2", v)
        for v in "DEF":
            s = self.go("test", v)
        self.assertEqual(len(s.records), 4)
        self.assertEqual(s.stable, 3)
        self.assertEqual(self.go("rollback --previous").current, s.previous)
        self.assertEqual(self.lab.state.stable, 3)

    def test_same_id_reconciles(self):
        original = self.go("switch")
        self.lab.calls.clear()
        self.assertEqual(self.go("switch"), original)
        self.assertEqual(self.lab.calls, ["server", "agent", "apply", "reconcile"])
        with self.assertRaises(TimeoutError):
            self.go("switch", fail="verify")
        self.assertEqual(self.go("abort-pending"), original)

    def test_failed_numbered_rollback(self):
        self.go("switch")
        self.go("switch", "B")
        with self.assertRaises(TimeoutError):
            self.go("rollback 1", fail="verify")
        self.assertEqual(self.lab.state.stable, 2)
        self.assertEqual(self.go("resume").stable, 1)

    def test_failed_switch_keeps_stable(self):
        s = self.go("switch")
        with self.assertRaises(TimeoutError):
            self.go("switch", "B", "verify")
        with self.assertRaises(RuntimeError):
            self.go("test", "C")
        with self.assertRaises(RuntimeError):
            self.go("switch", "C")
        self.assertEqual(self.go("rollback"), s)

    def test_replace_failed_initial_switch(self):
        with self.assertRaises(TimeoutError):
            self.go("switch", "A", "verify")
        with self.assertRaises(RuntimeError):
            self.go("test", "B")
        self.lab.calls.clear()
        state = self.go("switch", "B")
        self.assertEqual(self.lab.calls, ["server", "agent", "apply", "reconcile"])
        self.assertIsNone(state.pending)
        self.assertEqual(state.stable, 1)
        self.assertEqual(state.generation(1).git, "B")
        self.assertIsNone(state.prior)

    def test_initial_switch_cannot_replace_other_pending_work(self):
        for command, failure in [("switch", "apply"), ("test", "verify")]:
            self.lab = Memory()
            with self.assertRaises(OSError):
                self.go(command, "A", failure)
            pending = self.lab.state.pending
            with self.assertRaises(RuntimeError):
                self.go("switch", "B")
            self.assertEqual(self.lab.state.pending, pending)

    def test_partial_apply(self):
        s = self.go("switch")
        for cmd in ("test", "resume", "resume"):
            with self.assertRaises(OSError):
                self.go(cmd, "B", "apply")
            self.assertEqual(self.lab.state.current, s.current)
        with self.assertRaises(RuntimeError):
            self.go("test", "C")
        with self.assertRaises(OSError):
            self.go("abort-pending", fail="apply")
        self.assertEqual(self.go("resume"), s)

    def test_lost_commit_response(self):
        with self.assertRaises(OSError):
            self.go("switch", fail="commit")
        self.assertIsNone(self.lab.state.pending)
        self.go("resume")
        self.assertEqual(self.lab.calls.count("apply"), 1)

    def test_staging(self):
        for failure in ("agent", "offline", "gate"):
            self.lab = Memory()
            with self.assertRaises((RuntimeError, OSError)):
                self.go("test", fail=failure)
            self.assertNotIn("apply", self.lab.calls)
            self.lab.roles = ("server",)
            self.lab.calls.clear()
            self.go("resume")
            self.assertNotIn("agent", self.lab.calls)
            self.assertIsNone(self.lab.state.stable)

    def test_participation(self):
        def node(n, status):
            return {
                "metadata": {"name": n},
                "status": {"conditions": [{"type": "Ready", "status": status}]},
            }

        roles = {"server": "pi", "agent": "laptop"}
        for ready in ("False", "Unknown"):
            self.assertEqual(
                eligible([node("pi", "True"), node("laptop", ready)], roles),
                ("server",),
            )
        self.assertEqual(eligible([node("pi", "True")], roles), ("server",))
        with self.assertRaises(RuntimeError):
            eligible([], roles)
        plan = Plan(
            {"agent": Runtime("b", {})},
            {"extra": Policy((), ("agent",))},
            "image",
            "app",
            "env",
            "decl",
            (),
        )
        self.assertFalse(checks(plan, ("server",)))
        plan = replace(plan, policy={"extra": Policy((), ("agent",), required=True)})
        with self.assertRaises(RuntimeError):
            checks(plan, ("server",))

    def test_rollout(self):
        labels = {"revision": "B"}
        obj = {
            "metadata": {"generation": 2},
            "spec": {"template": {"spec": {"nodeSelector": labels}}},
            "status": {
                "observedGeneration": 2,
                "updatedReplicas": 2,
                "replicas": 2,
                "availableReplicas": 2,
                "readyReplicas": 2,
                "updatedNumberScheduled": 2,
            },
        }

        def pod(n):
            return {
                "metadata": {},
                "spec": {"nodeName": n, "nodeSelector": labels},
                "status": {"conditions": [{"type": "Ready", "status": "True"}]},
            }

        pods = [pod("pi"), pod("laptop")]
        for policy in (Policy((), (), replicas=2), Policy((), (), daemon=True)):

            def ready(policy=policy):
                return complete(obj, policy, {"pi", "laptop"}, pods, labels)

            self.assertTrue(ready())
            pods[1]["spec"]["nodeSelector"] = {"revision": "A"}
            self.assertFalse(ready())
            pods[1] = pod("laptop")
            pods[1]["status"]["conditions"][0]["status"] = "False"
            self.assertFalse(ready())
            pods[1] = pod("laptop")
            obj["status"]["observedGeneration"] = 1
            self.assertFalse(ready())
            obj["status"]["observedGeneration"] = 2

    def test_replicaset_ownership(self):
        key = "deployment.kubernetes.io/revision"

        def owned(uid, parent, revision="2", replicas=1):
            return {
                "metadata": {
                    "uid": uid,
                    "annotations": {key: revision},
                    "ownerReferences": [{"controller": True, "uid": parent}],
                },
                "spec": {"replicas": replicas, "nodeName": "pi"},
            }

        controller = owned("deployment", None)
        new = owned("new", "deployment")
        old = owned("old", "deployment", "1")
        current = owned("candidate", "new")
        pods = [owned("stale", "old"), current, owned("other", "unrelated")]
        self.assertEqual(
            candidate_pods(controller, pods, [old, new], {"pi"}, False), []
        )
        old["spec"]["replicas"] = 0
        self.assertEqual(
            candidate_pods(controller, pods, [old, new], {"pi"}, False), [current]
        )
        self.assertEqual(candidate_pods(new, pods, [], {"laptop"}, True), [])
        self.assertEqual(candidate_pods(new, pods, [], {"pi"}, True), [current])

    def test_git_preflight(self):
        with tempfile.TemporaryDirectory() as td, contextlib.chdir(td):

            def git(*args):
                subprocess.run(["git", *args], check=True)

            git("init", "-q")
            Path("version").write_text("one")
            with self.assertRaises(ValueError):
                build("test")
            git("add", "version")
            with self.assertRaises(ValueError):
                build("switch")
            git(
                "-c",
                "user.name=lab",
                "-c",
                "user.email=lab@example.invalid",
                "commit",
                "--no-gpg-sign",
                "-qm",
                "one",
            )
            Path("version").write_text("two")
            with self.assertRaises(ValueError):
                build("switch")

    def test_immutable(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "entry"
            link(p, "one")
            link(p, "one")
            with self.assertRaises(RuntimeError):
                link(p, "two")


if __name__ == "__main__":
    unittest.main()
