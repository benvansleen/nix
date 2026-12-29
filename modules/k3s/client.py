"""Forward one node request to a systemd socket, preserving helper stdout."""

import json
import socket
import sys


def exchange(path: str, request: bytes) -> str:
    with socket.socket(socket.AF_UNIX) as conn:
        conn.settimeout(120)
        conn.connect(path)
        conn.sendall(request)
        conn.shutdown(socket.SHUT_WR)
        with conn.makefile("rb") as stream:
            raw = stream.read()
            if not raw:
                raise ValueError("node helper closed the socket without a reply")
            response = json.loads(raw)
    if not isinstance(response, str):
        raise TypeError("invalid node response")
    return response


if __name__ == "__main__":
    try:
        print(exchange("/run/k3s-nix.sock", sys.stdin.buffer.read()))
    except (OSError, TypeError, ValueError) as exc:
        sys.exit(f"k3s-nix: {exc}; check journalctl -u 'k3s-nix@*'")
