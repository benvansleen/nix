"""Loopback transport tests with disposable keys; no deployment or host SSH config."""

import json
import os
import pwd
import socket
import subprocess as sp
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
MODULE = HERE / "../../../modules/kubernetes/opencode"
REMOTE = "unix:///tmp/identity/nix.sock"


def output(*args, **kwargs):
    return sp.check_output(args, timeout=60, text=True, **kwargs).strip()


def project(d, role, entries):
    mount = d / (role + "-secret")
    version = mount / "..v1"
    version.mkdir(parents=True)
    (mount / "..data").symlink_to(version.name)
    for name, source in entries.items():
        file = version / name
        file.write_bytes((d / source).read_bytes())
        file.chmod(0o444)
        (mount / name).symlink_to("..data/" + name)
    dest = d / role
    output("bash", MODULE / "scripts/identity.sh", mount, dest, *entries)
    assert dest.stat().st_mode & 0o777 == 0o700
    for file in dest.iterdir():
        assert file.stat().st_mode & 0o777 == 0o600
        assert file.stat().st_uid == os.getuid()
    for name in entries.keys() & {"key", "nix"}:
        assert (dest / name).read_bytes() == (mount / name).read_bytes()
    return dest


def main(d):
    assert os.getuid() != 0
    assert os.environ["NIX_REMOTE"] == REMOTE
    assert json.loads(output("nix", "store", "info", "--json"))["trusted"] is False
    app = Path(os.environ["CONTROLLER"])
    (d / "node_modules").symlink_to(app / "lib/node_modules")
    for name in ["listener", "move", "policy", "preview", "project", "server", "ssh", "terminal", "workspace"]:
        src = (app / "lib" / (name + ".js")).read_text()
        # Substitute disposable paths only, never SSH into the real checkout.
        src = src.replace("/usr/bin/opencode-shell", str(d / "test-shell"))
        src = src.replace("/usr/bin/opencode-git", str(app / "bin/opencode-git"))
        src = src.replace("/usr/bin/opencode-discover", str(app / "bin/opencode-discover"))
        src = src.replace("/usr/bin/opencode-pty", str(app / "bin/opencode-pty"))
        src = src.replace("/tmp/proc-", f"{d}/proc-")
        if name == "server":
            # Exercise native publication approvals outside any checkout.
            assert "preflight(location)" in src
            src = src.replace(
                "preflight(location)", "preflight({ ...location, directory: paths.home })"
            )
        if name == "policy":
            src = 'import { approval } from "./approval.mjs"\n' + src.replace(
                "const tools = yield* Tool.Service",
                "if (process.env.TEST_APPROVAL) yield* approval(location)\n"
                "    const tools = yield* Tool.Service",
            )
        (d / (name + ".js")).write_text(src)
    (d / "approval.mjs").write_bytes((HERE / "approval.mjs").read_bytes())
    for name in ["repo", "worker-home", "state"]:
        (d / name).mkdir()
    shell = d / "test-shell"
    shell.write_text('#!/bin/sh\nexport TEST_WORKER_SHELL=loaded\nexec /bin/bash "$@"\n')
    shell.chmod(0o700)
    (d / "direct-test.mjs").write_bytes((HERE / "direct-test.mjs").read_bytes())
    for name in ["key", "host", "nix", "builder"]:
        output("ssh-keygen", "-q", "-t", "ecdsa", "-b", "384", "-N", "", "-f", d / name)
    user = pwd.getpwuid(os.getuid()).pw_name
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    controller = project(d, "controller", {"key": "key"})
    worker = project(d, "worker", {"key": "host", "nix": "nix"})
    # Evaluate the same public files that get installed into the entrypoints.
    keys = {
        name: (d / f"{filename}.pub").read_text().strip()
        for name, filename in {
            "controller": "key",
            "worker": "host",
            "host": "builder",
            "workerNix": "nix",
        }.items()
    }
    files = json.loads(
        output(
            "nix",
            "eval",
            "--json",
            "--impure",
            "--expr",
            f'import {MODULE.resolve()}/_lib/ssh.nix {{ node="test-node"; keys=builtins.fromJSON (builtins.getEnv "TEST_PUBLIC_KEYS"); }}',
            env=dict(os.environ, TEST_PUBLIC_KEYS=json.dumps(keys)),
        )
    )
    for role, config in files.items():
        for name, text in config.items():
            (d / role / name).write_text(
                text.replace("/entrypoint/config/test-node", str(d / role))
                .replace("/tmp/identity", str(d / role))
                .replace("Port 2223", f"Port {port}")
                .replace("Port 2222", f"Port {port}")
            )
    client = controller / "ssh_config"
    client.write_text(
        client.read_text().replace("User ben", f"User {user}\n  HostName 127.0.0.1")
    )
    # StrictModes checks up to the login home. Give just this disposable
    # non-root sshd a private passwd entry rooted below world-writable /tmp.
    login = d / "login"
    script = Path(os.environ["NIX_LOGIN_SHELL"]).read_text()
    assert "export NIX_REMOTE=daemon\n" in script
    script = script.replace("/run/opencode-diagnostics/snapshot", str(d / "snapshot"))
    login.write_text(script.replace("NIX_REMOTE=daemon", f"NIX_REMOTE={REMOTE}"))
    login.chmod(0o700)
    (d / "group").write_text(f"users:x:{os.getgid()}:{user}\n")
    sshenv = dict(
        os.environ,
        LD_PRELOAD=os.environ["NSS_WRAPPER"],
        NSS_WRAPPER_PASSWD=str(d / "passwd"),
        NSS_WRAPPER_GROUP=str(d / "group"),
    )
    for nix in [False, True]:
        shell = login if nix else "/bin/sh"
        (d / "passwd").write_text(
            f"{user}:x:{os.getuid()}:{os.getgid()}:test:{d}:{shell}\n"
        )
        cfg = d / "sshd.conf"
        if nix:
            cfg.write_text(f"""ListenAddress 127.0.0.1
Port {port}
HostKey {d}/builder
AuthorizedKeysFile {d}/nix.pub
AllowUsers {user}
AuthenticationMethods publickey
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitTTY no
PermitUserRC no
DisableForwarding yes
PidFile none
""")
        else:
            cfg.write_text(
                "ListenAddress 127.0.0.1\n"
                + (worker / "sshd_config")
                .read_text()
                .replace("AllowUsers ben", f"AllowUsers {user}")
            )
        # Even though both test processes share a UID, only the client
        # may create symlinks. A server-side AddPermRoot must fail here.
        restrict = ["setpriv", "--no-new-privs", "--landlock-access", "fs:make-sym"]
        server = sp.Popen(
            (restrict if nix else []) + [os.environ["SSHD"], "-D", "-e", "-f", cfg],
            stderr=sp.PIPE,
            env=sshenv,
        )
        try:
            assert b"Server listening" in server.stderr.readline()
            if not nix:
                values = output(
                    "ssh",
                    "-F",
                    client,
                    "worker",
                    "printenv NIX_REMOTE NIX_CONFIG CHOKIDAR_INTERVAL",
                ).splitlines()
                assert values[0] == f"unix://{worker}/nix.sock"
                assert values[1] == "experimental-features = nix-command flakes"
                assert (
                    "StrictHostKeyChecking yes" in (worker / "ssh_config").read_text()
                )
                assert values[2] == "500"
                sp.run(
                    ["node", "direct-test.mjs"],
                    cwd=d,
                    check=True,
                    timeout=15,
                    env=dict(os.environ, WORKER_SSH_CONFIG=str(client)),
                )
                output("ssh", "-F", client, "-O", "check", "worker")
                (d / "controller-test.mjs").write_bytes(
                    (HERE / "controller-test.mjs").read_bytes()
                )
                sp.run(
                    ["node", "controller-test.mjs"],
                    cwd=d,
                    check=True,
                    timeout=60,
                    env=dict(os.environ, WORKER_SSH_CONFIG=str(client)),
                )
                continue
            # The account shell must ignore even a valid, harmless shell command.
            marker = d / "unexpected-shell"
            sp.run(
                [
                    "ssh",
                    "-F",
                    worker / "ssh_config",
                    f"{user}@127.0.0.1",
                    f"touch {marker}",
                ],
                stdin=sp.DEVNULL,
                capture_output=True,
                timeout=10,
                check=False,
            )
            assert not marker.exists()
            with socket.socket(socket.AF_UNIX) as listener:
                listener.bind(str(d / "snapshot"))
                listener.listen()
                listener.settimeout(5)
                with sp.Popen(
                    ["ssh", "-F", worker / "ssh_config", f"{user}@127.0.0.1", "host-diagnostics"],
                    stdout=sp.PIPE,
                ) as client_process:
                    with listener.accept()[0] as conn:
                        conn.sendall(b'{"test":true}\n')
                    assert client_process.communicate(timeout=5)[0] == b'{"test":true}\n'
                    assert client_process.returncode == 0
            test_relay(worker, user, values)
        finally:
            if (controller / "control").exists():
                sp.run(
                    ["ssh", "-F", client, "-O", "exit", "worker"],
                    timeout=5,
                    check=False,
                )
            server.terminate()
            server.wait(timeout=5)


def test_relay(worker, user, values):
    script = (MODULE / "scripts/worker.sh").read_text()
    script = script.replace("/tmp/identity", str(worker)).replace(
        "kata-nix@", user + "@"
    )
    # The foreground sshd stand-in signals readiness after the listener binds.
    stub = worker / "ready"
    stub.write_text("#!/bin/sh\necho ready\nexec sleep 120\n")
    stub.chmod(0o700)
    relay = sp.Popen(
        ["bash", "-c", script, "worker", worker, stub],
        env=dict(os.environ, NODE_IP="127.0.0.1"),
        stdout=sp.PIPE,
    )
    try:
        assert relay.stdout.readline() == b"ready\n"
        assert (worker / "nix.sock").stat().st_mode & 0o777 == 0o600
        env = dict(os.environ, NIX_REMOTE=values[0], NIX_CONFIG=values[1])
        info = json.loads(output("nix", "store", "info", "--json", env=env))
        assert info["trusted"] is False and info["url"] == values[0]
        # Worker HOME has the same path on the host, so the daemon can resolve GC roots.
        with tempfile.TemporaryDirectory(dir=Path.home()) as root:
            base = Path(root)
            expr = f"let p = import {os.environ['TEST_NIXPKGS']} {{}}; in "
            result = output(
                "nix",
                "build",
                "--offline",
                "--print-out-paths",
                "--profile",
                base / "profile",
                "--impure",
                "--expr",
                expr + 'p.runCommand "kata-relay-test" {} "echo success > $out"',
                cwd=root,
                env=env,
            )
            roots = output("nix-store", "--query", "--roots", result)
            for name in ["profile-1-link", "result"]:
                link = base / name
                assert link.is_symlink() and link.read_text().strip() == "success"
                assert str(link) in roots
            assert (base / "profile").resolve() == Path(result)
            shell = [
                "--offline",
                "--override-flake",
                "nixpkgs",
                "path:" + os.environ["TEST_NIXPKGS"],
                "--impure",
                "--expr",
                expr + 'p.mkShell { KATA_SHELL_TEST = "ok"; }',
            ]
            assert (
                output(
                    "nix",
                    "develop",
                    *shell,
                    "-c",
                    "printenv",
                    "KATA_SHELL_TEST",
                    cwd=root,
                    env=env,
                )
                == "ok"
            )
            # Exercise the profile operation used by nix-direnv without loading any .envrc.
            dev = output(
                "nix",
                "print-dev-env",
                *shell,
                "--json",
                "--profile",
                base / "dev",
                cwd=root,
                env=env,
            )
            assert json.loads(dev)["variables"]["KATA_SHELL_TEST"]["value"] == "ok"
            assert (base / "dev").exists()
        print(
            "PASS untrusted Unix store over SSH, result, profile, GC roots, develop and print-dev-env"
        )
    finally:
        relay.terminate()
        relay.wait(timeout=5)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        main(Path(tmp))
