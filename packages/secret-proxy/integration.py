"""Exercise the packaged proxy against a loopback TLS server with disposable keys."""

import http.client as http
import json
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Upstream(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        data = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.server.calls.append(
            (self.path, self.headers.get_all("Authorization"), self.headers.get("Cookie"), data)
        )
        self.send_response(200)
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self.wfile.write(b"2\r\nok\r\n0\r\n\r\n")


def port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def exercise(binary, root, upstream):
    metadata, proxy = port(), port()
    while metadata == proxy:
        proxy = port()
    route = dict(
        Name="test", Host="localhost", Port=upstream.server_port, AllowPrivate=True,
        Path="/", PathPrefix=True, Method="POST", Secret="test-token", Prefix="Bearer ",
    )
    config = root / "config.json"
    token = root / "test-token"
    env = dict(
        os.environ, SECRET_PROXY_CONFIG=str(config), SECRET_PROXY_SECRETS=str(root),
        SECRET_PROXY_CA_CERT=str(root / "ca.crt"), SECRET_PROXY_CA_KEY=str(root / "ca.key"),
        BROKER_ADDR=f"127.0.0.1:{metadata}", MITM_ADDR=f"127.0.0.1:{proxy}",
        SSL_CERT_FILE=str(root / "ca.crt"),
    )
    config.write_text(json.dumps({"Routes": [dict(route, Scheme="http")]}))
    result = subprocess.run([binary], env=env, capture_output=True, timeout=5)
    assert result.returncode and b"invalid scheme" in result.stdout
    config.write_text(json.dumps({"Routes": [route]}))
    context = ssl.create_default_context(cafile=str(root / "ca.crt"))

    def connect():
        client = http.HTTPSConnection("127.0.0.1", proxy, context=context, timeout=10)
        client.set_tunnel("localhost", 443)
        client.connect()
        return client

    with subprocess.Popen([binary], env=env, stderr=subprocess.PIPE) as proc:
        try:
            for _ in range(100):
                try:
                    with socket.create_connection(("127.0.0.1", metadata), timeout=1):
                        break
                except ConnectionRefusedError:
                    time.sleep(0.02)
            for listener, path, status in [
                (metadata, "/healthz", 200), (metadata, "/r/test", 404),
                (proxy, "http://localhost/", 405),
            ]:
                client = http.HTTPConnection("127.0.0.1", listener, timeout=5)
                client.request("GET", path)
                assert client.getresponse().status == status
                client.close()

            client = connect()
            original = client.sock
            for value in ("fake-first", "fake-second"):
                token.write_text(value)
                client.request("POST", "/demo?q=1", iter([b"one", b"two"]),
                               {"Authorization": "ignored", "Cookie": "ignored"}, encode_chunked=True)
                response = client.getresponse()
                assert response.status == 200 and response.read() == b"ok"
                assert client.sock is original
                assert upstream.calls.pop() == ("/demo?q=1", [f"Bearer {value}"], None, b"onetwo")
            client.close()

            client = connect()
            client.request("POST", "/", headers={"Content-Length": str(2**24 + 1), "Expect": "100-continue"})
            assert client.getresponse().status == 413
            client.close()
            client = connect()
            client.request("POST", "/", iter([b"x" * 65536] * 256 + [b"!"]), encode_chunked=True)
            assert client.getresponse().status == 413
            client.close()
            assert not upstream.calls
        finally:
            proc.terminate()
            logs = proc.communicate(timeout=8)[1]
            assert b"fake-first" not in logs and b"fake-second" not in logs


def main(binary):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)

        def openssl(*args):
            subprocess.run(["openssl", *args], cwd=root, check=True)

        openssl("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", "ca.key")
        openssl("req", "-new", "-x509", "-key", "ca.key", "-out", "ca.crt", "-subj", "/CN=test",
                "-addext", "basicConstraints=critical,CA:true", "-addext", "keyUsage=critical,keyCertSign")
        openssl("req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                "-nodes", "-keyout", "server.key", "-out", "server.csr", "-subj", "/CN=localhost")
        (root / "ext").write_text("subjectAltName=DNS:localhost\n")
        openssl("x509", "-req", "-in", "server.csr", "-CA", "ca.crt", "-CAkey", "ca.key",
                "-out", "server.crt", "-extfile", "ext")
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(root / "server.crt", root / "server.key")
        with ThreadingHTTPServer(("127.0.0.1", 0), Upstream) as server:
            server.calls = []
            server.socket = tls.wrap_socket(server.socket, server_side=True)
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                exercise(binary, root, server)
            finally:
                server.shutdown()
    print("PASS HTTPS-only forwarding, rotation, keep-alive, body limits and log redaction")


if __name__ == "__main__":
    main(sys.argv[1])
