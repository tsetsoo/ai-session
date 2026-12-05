#!/usr/bin/env python3
"""Offline egress proxy regressions: the proxy in a subprocess on 127.0.0.1, a local HTTP
server and a local TCP echo server. No real network: every allowed host is local, and a
denied host is never resolved."""
import http.server
import importlib.machinery
import importlib.util
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request

HERE = Path(__file__).resolve().parent
PROXY = HERE / "ai-todo-egress-proxy"


def load_proxy():
    loader = importlib.machinery.SourceFileLoader("ai_todo_egress_proxy", str(PROXY))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class HostAllowedTests(unittest.TestCase):
    def setUp(self):
        self.proxy = load_proxy()

    def test_exact_wildcard_case_and_suffix(self):
        allowed = self.proxy.host_allowed
        self.assertTrue(allowed("api.anthropic.com", ["api.anthropic.com"]))
        self.assertFalse(allowed("evil.api.anthropic.com", ["api.anthropic.com"]))
        self.assertTrue(allowed("a.sentry.io", ["*.sentry.io"]))
        self.assertTrue(allowed("a.b.sentry.io", ["*.sentry.io"]))
        self.assertFalse(allowed("sentry.io", ["*.sentry.io"]))
        self.assertTrue(allowed("SENTRY.IO", ["sentry.io"]))
        self.assertTrue(allowed("sentry.io", ["SENTRY.IO"]))
        self.assertFalse(allowed("sentry.io.evil.com", ["sentry.io"]))
        self.assertFalse(allowed("evilsentry.io", ["*.sentry.io"]))
        self.assertFalse(allowed("anything.example", []))

    def test_ip_literals_only_when_listed(self):
        allowed = self.proxy.host_allowed
        self.assertTrue(allowed("100.64.0.1", ["100.64.0.1"]))
        self.assertFalse(allowed("100.64.0.2", ["100.64.0.1"]))
        self.assertFalse(allowed("127.0.0.1", ["localhost"]))
        self.assertFalse(allowed("1.2.3.4", ["*.3.4"]))
        self.assertTrue(allowed("::1", ["::1"]))
        self.assertTrue(allowed("[::1]", ["::1"]))

    def test_base_rules_per_tool_and_hub(self):
        rules, hub_port = self.proxy.base_rules("claude", "http://100.64.0.7:8080/")
        for host in ("api.anthropic.com", "claude.ai", "console.anthropic.com", "statsig.anthropic.com",
                     "100.64.0.7", "sentry.io", "*.sentry.io", "crates.io", "*.crates.io",
                     "registry.npmjs.org", "pypi.org", "files.pythonhosted.org"):
            self.assertIn(host, rules)
        self.assertNotIn("api.openai.com", rules)
        self.assertNotIn("github.com", rules)
        self.assertEqual(hub_port, 8080)
        rules, hub_port = self.proxy.base_rules("codex", "http://hub.example")
        for host in ("api.openai.com", "chatgpt.com", "auth.openai.com", "hub.example"):
            self.assertIn(host, rules)
        self.assertNotIn("api.anthropic.com", rules)
        self.assertEqual(hub_port, 80)
        rules, hub_port = self.proxy.base_rules("claude", "")
        self.assertIsNone(hub_port)

    def test_allow_file_rules(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "egress-allow.conf"
            path.write_text("# builds\n\n  github.com  \n*.githubusercontent.com # raw files\n")
            self.assertEqual(self.proxy.load_allow_file(str(path)), ["github.com", "*.githubusercontent.com"])
            self.assertEqual(self.proxy.load_allow_file(str(Path(tmp) / "missing")), [])


class EchoServer:
    """A local TCP echo server (no TLS)."""

    def __init__(self):
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.echo, args=(conn,), daemon=True).start()

    @staticmethod
    def echo(conn):
        with conn:
            while True:
                data = conn.recv(4096)
                if not data:
                    return
                conn.sendall(data)

    def close(self):
        self.sock.close()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = ("path=%s host=%s" % (self.path, self.headers.get("Host"))).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class ProxyTests(unittest.TestCase):
    """The hub runs on localhost:<port>, so that port is the extra allowed one."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.http = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.http.server_address[1]
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.allow = self.dir / "egress-allow.conf"
        self.allow.write_text("# test\n")
        self.log = self.dir / "log" / "egress-denied.log"
        self.port_file = self.dir / "proxy.port"
        self.proc = subprocess.Popen(
            [sys.executable, str(PROXY), "--port", "0", "--tool", "claude",
             "--hub-url", "http://localhost:%d" % self.port, "--allow-file", str(self.allow),
             "--log", str(self.log), "--port-file", str(self.port_file)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self.proxy_port = self.wait_port(self.port_file)

    def tearDown(self):
        self.stop_proxy()
        self.http.shutdown()
        self.http.server_close()
        self.tmp.cleanup()

    def stop_proxy(self):
        self.proc.kill()
        self.proc.wait()
        self.proc.stderr.close()

    def wait_port(self, path):
        for _ in range(100):
            if path.exists() and path.read_text().strip():
                return int(path.read_text().strip())
            time.sleep(0.05)
        self.fail("the proxy wrote no port file")

    def request(self, raw):
        with socket.create_connection(("127.0.0.1", self.proxy_port), timeout=5) as conn:
            conn.sendall(raw)
            data = b""
            while True:
                chunk = conn.recv(4096)
                if not chunk:
                    return data
                data += chunk

    def log_lines(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def connect(self, target):
        conn = socket.create_connection(("127.0.0.1", self.proxy_port), timeout=5)
        conn.sendall(b"CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n" % (target.encode(), target.encode()))
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = conn.recv(1)
            if not chunk:
                break
            head += chunk
        return conn, head

    def test_listens_on_loopback_only(self):
        lines = subprocess.run(["lsof", "-nP", "-a", "-p", str(self.proc.pid), "-iTCP", "-sTCP:LISTEN"],
                               capture_output=True, text=True).stdout if shutil.which("lsof") else ""
        if lines:
            self.assertIn("127.0.0.1:%d" % self.proxy_port, lines)
            self.assertNotIn("*:%d" % self.proxy_port, lines)

    def test_connect_allowed_passes_bytes_both_ways(self):
        echo = EchoServer()
        self.addCleanup(echo.close)
        # The hub's port is allowed for any allowed host: point the hub at the echo server.
        self.stop_proxy()
        self.port_file.unlink()
        self.proc = subprocess.Popen(
            [sys.executable, str(PROXY), "--port", "0", "--tool", "claude",
             "--hub-url", "http://localhost:%d" % echo.port, "--allow-file", str(self.allow),
             "--log", str(self.log), "--port-file", str(self.port_file)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self.proxy_port = self.wait_port(self.port_file)
        conn, head = self.connect("localhost:%d" % echo.port)
        with conn:
            self.assertTrue(head.startswith(b"HTTP/1.1 200"), head)
            payload = b"\x16\x03\x01 opaque bytes"
            conn.sendall(payload)
            got = b""
            while len(got) < len(payload):
                chunk = conn.recv(4096)
                if not chunk:
                    break
                got += chunk
            self.assertEqual(got, payload)
        self.assertEqual(self.log_lines(), [])

    def test_connect_not_listed_is_403_and_logged_once(self):
        conn, head = self.connect("notlisted.invalid:443")
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        lines = self.log_lines()
        self.assertEqual(len(lines), 1, lines)
        self.assertTrue(lines[0].endswith(" notlisted.invalid:443"), lines)

    def test_connect_allowed_host_wrong_port_is_403(self):
        conn, head = self.connect("localhost:22")
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        self.assertEqual(len(self.log_lines()), 1)
        self.assertTrue(self.log_lines()[0].endswith(" localhost:22"))

    def test_connect_ip_literal_not_listed_is_403(self):
        # localhost is allowed (the hub) and resolves to 127.0.0.1, but the literal isn't listed.
        conn, head = self.connect("127.0.0.1:%d" % self.port)
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        conn, head = self.connect("[::1]:%d" % self.port)
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        self.assertEqual(len(self.log_lines()), 2)

    def test_plain_get_allowed_is_forwarded(self):
        data = self.request(b"GET http://localhost:%d/api/x?y=1 HTTP/1.1\r\nHost: localhost:%d\r\n"
                            b"Proxy-Connection: keep-alive\r\n\r\n" % (self.port, self.port))
        self.assertTrue(data.startswith(b"HTTP/1.0 200") or data.startswith(b"HTTP/1.1 200"), data)
        self.assertIn(b"path=/api/x?y=1 host=localhost:%d" % self.port, data)

    def test_plain_get_other_is_403_and_log_has_no_path(self):
        data = self.request(b"GET http://other.invalid:%d/secret?token=abc HTTP/1.1\r\nHost: other.invalid\r\n\r\n"
                            % self.port)
        self.assertTrue(data.startswith(b"HTTP/1.1 403"), data)
        lines = self.log_lines()
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].endswith(" other.invalid:%d" % self.port), lines)
        self.assertNotIn("secret", lines[0])
        self.assertNotIn("token", lines[0])

    def test_allow_file_adds_hosts(self):
        self.allow.write_text("other.test\n")
        self.stop_proxy()
        self.port_file.unlink()
        self.proc = subprocess.Popen(
            [sys.executable, str(PROXY), "--port", "0", "--tool", "claude", "--hub-url", "",
             "--allow-file", str(self.allow), "--log", str(self.log), "--port-file", str(self.port_file)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self.proxy_port = self.wait_port(self.port_file)
        # Listed, but port 8 isn't 80, 443 or a hub port (no hub here): refused before resolving.
        conn, head = self.connect("other.test:8")
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        # Listed, allowed port, unresolvable: 502, not logged as a denial.
        conn, head = self.connect("other.test:443")
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 502"), head)
        self.assertEqual(len(self.log_lines()), 1)

    def test_malformed_requests_are_400(self):
        self.assertTrue(self.request(b"NONSENSE\r\n\r\n").startswith(b"HTTP/1.1 400"))
        self.assertTrue(self.request(b"GET /relative HTTP/1.1\r\nHost: localhost\r\n\r\n").startswith(b"HTTP/1.1 400"))
        self.assertTrue(self.request(b"CONNECT bad host:443 HTTP/1.1\r\n\r\n").startswith(b"HTTP/1.1 400"))

    def test_clients_honour_proxy_variables_for_the_hub(self):
        # The worker's helpers reach the plain-http hub through the proxy: urllib (ai-todo-watch)
        # and curl (ai-todo-hook) both read http_proxy. The launcher's NO_PROXY never names the
        # hub's tailnet address.
        proxy_url = "http://127.0.0.1:%d" % self.proxy_port
        env_keys = ("http_proxy", "HTTP_PROXY", "no_proxy", "NO_PROXY")
        saved = {k: os.environ.get(k) for k in env_keys}
        try:
            os.environ["http_proxy"] = os.environ["HTTP_PROXY"] = proxy_url
            os.environ["no_proxy"] = os.environ["NO_PROXY"] = ""
            with urllib.request.urlopen("http://localhost:%d/api/watch" % self.port, timeout=5) as response:
                self.assertIn(b"path=/api/watch", response.read())
            self.assertFalse(urllib.request.proxy_bypass_environment(
                "100.64.0.7", {"http": proxy_url, "no": "localhost,127.0.0.1"}))
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
        self.assertEqual(self.log_lines(), [])
        if shutil.which("curl"):
            env = dict(os.environ, http_proxy=proxy_url, NO_PROXY="", no_proxy="")
            out = subprocess.run(["curl", "-s", "http://other.invalid:%d/x" % self.port],
                                 env=env, capture_output=True, text=True, timeout=10).stdout
            self.assertIn("egress denied", out)
            self.assertEqual(len(self.log_lines()), 1)


class ParentTests(unittest.TestCase):
    def test_exits_within_two_seconds_of_its_parent(self):
        with tempfile.TemporaryDirectory() as tmp:
            port_file = Path(tmp) / "port"
            # sh starts the proxy, prints its pid, and exits when its stdin closes.
            parent = subprocess.Popen(
                ["sh", "-c", '"$0" "$1" --port 0 --tool claude --hub-url "" --allow-file "$2/none" '
                 '--log "$2/log" --port-file "$2/port" </dev/null >/dev/null 2>&1 & echo $!; read x',
                 sys.executable, str(PROXY), tmp],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
            pid = int(parent.stdout.readline())
            for _ in range(100):
                if port_file.exists():
                    break
                time.sleep(0.05)
            self.assertTrue(port_file.exists(), "the proxy wrote no port file")
            os.kill(pid, 0)
            parent.stdin.close()
            parent.wait()
            parent.stdout.close()
            deadline = time.time() + 2
            alive = True
            while time.time() < deadline:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    alive = False
                    break
                time.sleep(0.05)
            if alive:
                os.kill(pid, 9)
            self.assertFalse(alive, "the proxy outlived its parent by 2 s")


if __name__ == "__main__":
    unittest.main()
