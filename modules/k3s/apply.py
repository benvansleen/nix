"""Server-only, unprivileged launcher for the recorded nixidy program."""

import json
import os
import pwd
import re
import subprocess
import sys
from pathlib import Path

PINS = Path("/nix/var/nix/gcroots/k3s/apply")


def launch(request: dict[str, str]) -> None:
    uid = os.geteuid()
    if uid == 0 or pwd.getpwuid(uid).pw_name != "ben":
        raise PermissionError("manifest application requires the ben account")
    cluster = subprocess.check_output(
        [
            "kubectl",
            "get",
            "namespace",
            "kube-system",
            "-o",
            "jsonpath={.metadata.uid}",
        ],
        text=True,
    ).strip()
    if not cluster or cluster != request["cluster"]:
        raise RuntimeError("server user kubeconfig points to a different cluster")
    if request["action"] == "check":
        return
    if request["action"] != "apply":
        raise ValueError("unsupported operation")
    ident = request["id"]
    if not re.fullmatch("[a-f0-9]{64}", ident):
        raise ValueError("invalid deployment ID")
    path = os.readlink(PINS / ident)
    if path != request["apply"] or not re.fullmatch(
        r"/nix/store/[a-z0-9]{32}-k3s-apply", path
    ):
        raise ValueError("apply package is not pinned for this deployment")
    os.execv(path, [path])


if __name__ == "__main__":
    launch(json.load(sys.stdin))
