"""Expose Playwright's MCP catalog over stdio without starting an idle pod."""

import json
import os
import subprocess
import sys
import time
from http.client import HTTPConnection, HTTPException
from pathlib import Path

VERSION = "2025-06-18"
INIT = {
    "protocolVersion": VERSION,
    "capabilities": {},
    "clientInfo": {"name": "opencode-browser", "version": "1"},
}
POWER_OFF = {
    "name": "browser_power_off",
    "description": (
        "Scale this node's Playwright pod back to zero after the task. "
        "This terminates other browser sessions on the same node too."
    ),
    "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
}


def rpc(method, params, identifier=None):
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if identifier is not None:
        message["id"] = identifier
    return message


def catalog(command):
    # Run during the Nix build. Listing tools needs neither Firefox nor k3s.
    with subprocess.Popen(
        command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True
    ) as proc:
        try:
            for message in (
                rpc("initialize", INIT, 1),
                rpc("notifications/initialized", {}),
                rpc("tools/list", {}, 2),
            ):
                print(json.dumps(message), file=proc.stdin, flush=True)
                if "id" in message:
                    while True:
                        response = json.loads(proc.stdout.readline())
                        if response.get("id") == message["id"]:
                            break
                    result = response["result"]
            # Local paths would refer to the browser pod, not the project.
            exclude = {"browser_run_code_unsafe", "browser_file_upload", "browser_drop"}
            return [t for t in result["tools"] if t["name"] not in exclude]
        finally:
            proc.terminate()


def scale(count):
    if not Path("/var/run/secrets/kubernetes.io/serviceaccount/token").is_file():
        raise RuntimeError("Playwright scaling requires the OpenCode pod identity")
    kube = ["kubectl", "--kubeconfig=/dev/null", "-n", "opencode"]
    target = "deployment/" + os.environ["PLAYWRIGHT_DEPLOYMENT"]
    args = [["scale", target, f"--replicas={count}"]]
    if count:
        args.append(["rollout", "status", target, "--timeout=90s"])
    for cmd in args:
        subprocess.run(kube + cmd, stdout=sys.stderr, timeout=100, check=True)


class Browser:
    def __init__(self, address):
        self.address = address
        self.session = None

    def send(self, message=None):
        headers = {
            "Accept": "application/json, text/event-stream",
            "Content-Type": "application/json",
            "MCP-Protocol-Version": VERSION,
        }
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        conn = HTTPConnection(self.address, timeout=120)
        try:
            if message is None:
                conn.request("DELETE", "/mcp", headers=headers)
                conn.getresponse()
                return
            conn.request("POST", "/mcp", json.dumps(message), headers)
            response = conn.getresponse()
            if response.status >= 400:
                raise RuntimeError(f"Playwright returned HTTP {response.status}")
            if message["method"] == "initialize":
                self.session = response.headers["Mcp-Session-Id"]
                if not self.session:
                    raise RuntimeError("Missing Playwright session ID")
            if "id" not in message:
                return
            if response.headers.get_content_type() == "application/json":
                return json.load(response)
            # Playwright emits one JSON object per SSE data line.
            for line in response:
                if line.startswith(b"data:") and line[5:].strip():
                    event = json.loads(line[5:])
                    if event.get("id") == message["id"]:
                        return event
            raise RuntimeError("Playwright closed the stream before replying")
        finally:
            conn.close()

    def call(self, message):
        if message["params"]["name"] == POWER_OFF["name"]:
            scale(0)
            self.session = None
            return {"content": [{"type": "text", "text": "Scaled Playwright to zero"}]}
        try:
            if not self.session:
                scale(1)
                # Service routing can lag behind the Deployment ready condition.
                for attempt in range(6):
                    try:
                        self.send(rpc("initialize", INIT, 1))
                        break
                    except OSError:
                        if attempt == 5:
                            raise
                        time.sleep(1)
                self.send(rpc("notifications/initialized", {}))
            reply = self.send(message)
            if "error" in reply:
                raise RuntimeError(reply["error"]["message"])
            return reply["result"]
        except Exception:
            # Never replay a failed click or form submission automatically.
            self.session = None
            raise


def serve(address, tools):
    browser = Browser(address)
    names = {tool["name"] for tool in tools}
    try:
        for line in sys.stdin:
            message = json.loads(line)
            if "id" not in message:
                continue
            response = {"jsonrpc": "2.0", "id": message["id"]}
            try:
                match message["method"]:
                    case "initialize":
                        response["result"] = {
                            "protocolVersion": VERSION,
                            "capabilities": {"tools": {}},
                            "serverInfo": INIT["clientInfo"],
                        }
                    case "tools/list":
                        response["result"] = {"tools": tools}
                    case "tools/call" if message["params"]["name"] in names:
                        response["result"] = browser.call(message)
                    case "ping":
                        response["result"] = {}
                    case _:
                        response["error"] = {
                            "code": -32601,
                            "message": "Unknown method or tool",
                        }
            except (
                HTTPException,
                OSError,
                RuntimeError,
                ValueError,
                KeyError,
                subprocess.SubprocessError,
            ) as error:
                response["error"] = {"code": -32603, "message": str(error)}
            print(json.dumps(response), flush=True)
    finally:
        if browser.session:
            browser.send()


if __name__ == "__main__":
    if sys.argv[1] == "catalog":
        print(json.dumps(catalog(sys.argv[2:])))
    else:
        serve(sys.argv[1], [*json.loads(Path(sys.argv[2]).read_text()), POWER_OFF])
