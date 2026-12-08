#!/usr/bin/env python3
"""Offline egress proxy regressions: the proxy in a subprocess on 127.0.0.1, a local HTTP
server and a local TCP echo server. No real network: every allowed host is local, and a
denied host is never resolved."""
import http.server
import json
import importlib.machinery
import importlib.util
import os
import resource
from pathlib import Path
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request

HERE = Path(__file__).resolve().parent
PROXY = Path(os.environ.get("AI_TODO_EGRESS_PROXY_UNDER_TEST") or HERE / "ai-todo-egress-proxy")


def read_all(conn):
    data = b""
    while True:
        try:
            chunk = conn.recv(4096)
        except (ConnectionResetError, socket.timeout):
            return data
        if not chunk:
            return data
        data += chunk


def read_n(conn, n):
    data = b""
    while len(data) < n:
        chunk = conn.recv(4096)
        if not chunk:
            break
        data += chunk
    return data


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
                     "registry.npmjs.org", "pypi.org", "files.pythonhosted.org",
                     "proxy.golang.org", "sum.golang.org", "storage.googleapis.com"):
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


def client_hello(server_name):
    """The first TLS record a real client (Python's ssl) sends for this name."""
    context = ssl.create_default_context()
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    tls = context.wrap_bio(incoming, outgoing, server_hostname=server_name)
    if server_name is None:
        context.check_hostname = False
        tls = context.wrap_bio(incoming, outgoing, server_hostname=None)
    try:
        tls.do_handshake()
    except ssl.SSLWantReadError:
        pass
    return outgoing.read()


def with_extension(hello, kind, payload=b""):
    """The same ClientHello with one more extension, every length fixed up."""
    record = bytearray(hello)
    body_start = 5 + 4
    p = body_start + 2 + 32
    p += 1 + record[p]
    p += 2 + struct.unpack(">H", record[p:p + 2])[0]
    p += 1 + record[p]
    ext_len = struct.unpack(">H", record[p:p + 2])[0]
    extra = struct.pack(">HH", kind, len(payload)) + payload
    record[p:p + 2] = struct.pack(">H", ext_len + len(extra))
    insert_at = p + 2 + ext_len
    record[insert_at:insert_at] = extra
    record[3:5] = struct.pack(">H", struct.unpack(">H", record[3:5])[0] + len(extra))
    hs_len = int.from_bytes(record[6:9], "big") + len(extra)
    record[6:9] = hs_len.to_bytes(3, "big")
    return bytes(record)


class ClientHelloTests(unittest.TestCase):
    def setUp(self):
        self.proxy = load_proxy()

    def test_reads_sni_and_waits_for_more(self):
        hello = client_hello("api.anthropic.com")
        self.assertEqual(self.proxy.client_hello_sni(hello), (True, "api.anthropic.com", False))
        self.assertEqual(self.proxy.client_hello_sni(hello[:3])[0], False)
        self.assertEqual(self.proxy.client_hello_sni(hello[:40])[0], False)

    def test_no_sni_ech_and_not_tls(self):
        self.assertEqual(self.proxy.client_hello_sni(client_hello(None))[1], None)
        self.assertTrue(self.proxy.client_hello_sni(with_extension(client_hello("a.example"), 0xFE0D, b"x"))[2])
        for junk in (b"GET / HTTP/1.1\r\n\r\n", b"\x16\x03\x01\x00\x05\x02\x00\x00\x01\x00"):
            with self.assertRaises(ValueError):
                self.proxy.client_hello_sni(junk)


class EchoServer:
    """A local TCP echo server (no TLS) that counts the bytes it got."""

    def __init__(self):
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        self.received = 0
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.echo, args=(conn,), daemon=True).start()

    def echo(self, conn):
        with conn:
            while True:
                try:
                    data = conn.recv(4096)
                except OSError:
                    return
                if not data:
                    return
                self.received += len(data)
                conn.sendall(data)

    def close(self):
        self.sock.close()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        size = int(self.headers.get("Content-Length") or 0)
        data = self.rfile.read(size)
        body = b"posted=" + data
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        hosts = self.headers.get_all("Host") or []
        body = ("path=%s host=%s hosts=%d" % (self.path, ",".join(hosts), len(hosts))).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class RecordingUpstream:
    """A raw upstream that records every byte of every connection, answers the first request
    on each with 200, and keeps reading (to catch pipelined bytes) until the client goes
    quiet for half a second."""

    def __init__(self):
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        self.connections = []
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            record = bytearray()
            self.connections.append(record)
            threading.Thread(target=self.handle, args=(conn, record), daemon=True).start()

    @staticmethod
    def handle(conn, record):
        with conn:
            conn.settimeout(0.5)
            answered = False
            while True:
                try:
                    data = conn.recv(4096)
                except OSError:
                    return
                if not data:
                    return
                record += data
                if not answered and b"\r\n\r\n" in record:
                    answered = True
                    try:
                        conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
                    except OSError:
                        return

    def received(self):
        time.sleep(0.8)
        return [bytes(r) for r in self.connections]

    def close(self):
        self.sock.close()


class QuietServer(http.server.ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        pass  # the reset tests drop clients mid-reply


class ProxyTests(unittest.TestCase):
    """The hub runs on localhost:<port>, so that port is the extra allowed one for plain
    HTTP; an echo server stands in for TLS port 443 (--tls-port)."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.http = QuietServer(("127.0.0.1", 0), Handler)
        self.port = self.http.server_address[1]
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        self.echo = EchoServer()
        self.upstream = RecordingUpstream()
        self.allow = self.dir / "egress-allow.conf"
        self.allow.write_text("# test\n")
        self.log = self.dir / "log" / "egress-denied.log"
        self.port_file = self.dir / "proxy.port"
        self.stderr = self.dir / "stderr"
        self.proc = None
        self.start_proxy()

    def start_proxy(self, hub="http://localhost:%(port)d", tls_port=True, preexec=None):
        if self.proc is not None:
            self.stop_proxy()
        if self.port_file.exists():
            self.port_file.unlink()
        args = [sys.executable, "-I", "-B", str(PROXY), "--port", "0", "--tool", "claude",
                "--hub-url", hub % {"port": self.port}, "--allow-file", str(self.allow),
                "--log", str(self.log), "--port-file", str(self.port_file)]
        if tls_port:
            args += ["--tls-port", str(self.echo.port)]
        with open(self.stderr, "ab") as err:
            self.proc = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                         stderr=err, preexec_fn=preexec)
        self.proxy_port = self.wait_port(self.port_file)

    def tearDown(self):
        self.stop_proxy()
        self.echo.close()
        self.upstream.close()
        self.http.shutdown()
        self.http.server_close()
        self.tmp.cleanup()

    def stop_proxy(self):
        self.proc.kill()
        self.proc.wait()
        self.proc = None

    def wait_port(self, path):
        for _ in range(100):
            if path.exists() and path.read_text().strip():
                return int(path.read_text().strip())
            time.sleep(0.05)
        self.fail("the proxy wrote no port file")

    def request(self, raw):
        with socket.create_connection(("127.0.0.1", self.proxy_port), timeout=5) as conn:
            conn.sendall(raw)
            return read_all(conn)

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

    def test_connect_with_matching_sni_passes_bytes_both_ways(self):
        conn, head = self.connect("localhost:%d" % self.echo.port)
        with conn:
            self.assertTrue(head.startswith(b"HTTP/1.1 200"), head)
            hello = client_hello("LOCALHOST.")
            conn.sendall(hello)
            # The exact ClientHello bytes reach upstream (here echoed back), then anything else.
            self.assertEqual(read_n(conn, len(hello)), hello)
            conn.sendall(b"\x17\x03\x03 opaque")
            self.assertEqual(read_n(conn, 10), b"\x17\x03\x03 opaque")
        self.assertEqual(self.log_lines(), [])

    def test_connect_with_other_sni_is_closed_and_logged(self):
        conn, head = self.connect("localhost:%d" % self.echo.port)
        with conn:
            self.assertTrue(head.startswith(b"HTTP/1.1 200"), head)
            conn.sendall(client_hello("attacker.example"))
            self.assertEqual(read_all(conn), b"")
        self.assertEqual(self.echo.received, 0)
        self.assertEqual(self.log_lines_after(1)[0].split(" ", 1)[1],
                         "attacker.example:%d sni-mismatch" % self.echo.port)

    def test_connect_without_sni_with_ech_or_not_tls_is_closed_and_logged(self):
        for payload, reason in ((client_hello(None), "no-sni"),
                                (with_extension(client_hello("localhost"), 0xFE0D, b"x"), "ech"),
                                (b"GET / HTTP/1.1\r\nHost: attacker.example\r\n\r\n", "not-tls")):
            conn, head = self.connect("localhost:%d" % self.echo.port)
            with conn:
                self.assertTrue(head.startswith(b"HTTP/1.1 200"), head)
                conn.sendall(payload)
                self.assertEqual(read_all(conn), b"", reason)
            self.assertTrue(self.log_lines_after(1)[-1].endswith(" localhost:%d %s" % (self.echo.port, reason)),
                            self.log_lines())
            self.log.unlink()
        self.assertEqual(self.echo.received, 0)

    def log_lines_after(self, count):
        for _ in range(40):
            if len(self.log_lines()) >= count:
                break
            time.sleep(0.05)
        lines = self.log_lines()
        self.assertEqual(len(lines), count, lines)
        return lines

    def test_connect_not_listed_is_403_and_logged_once(self):
        conn, head = self.connect("notlisted.invalid:443")
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        lines = self.log_lines()
        self.assertEqual(len(lines), 1, lines)
        self.assertTrue(lines[0].endswith(" notlisted.invalid:443"), lines)

    def test_connect_only_to_tls_ports(self):
        # Port 22, the hub's port and 80 are refused for CONNECT: the hub is reached by
        # absolute-URI requests.
        for port in (22, self.port, 80):
            conn, head = self.connect("localhost:%d" % port)
            conn.close()
            self.assertTrue(head.startswith(b"HTTP/1.1 403"), (port, head))
            self.assertTrue(self.log_lines()[-1].endswith(" localhost:%d" % port))
        self.assertEqual(len(self.log_lines()), 3)

    def test_connect_ip_literal_not_listed_is_403(self):
        # localhost is allowed (the hub) and resolves to 127.0.0.1, but the literal isn't listed.
        conn, head = self.connect("127.0.0.1:%d" % self.echo.port)
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        conn, head = self.connect("[::1]:%d" % self.echo.port)
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        self.assertEqual(len(self.log_lines()), 2)

    def test_plain_get_allowed_is_forwarded(self):
        data = self.request(b"GET http://localhost:%d/api/x?y=1 HTTP/1.1\r\nHost: localhost:%d\r\n"
                            b"Proxy-Connection: keep-alive\r\n\r\n" % (self.port, self.port))
        self.assertTrue(data.startswith(b"HTTP/1.0 200") or data.startswith(b"HTTP/1.1 200"), data)
        self.assertIn(b"path=/api/x?y=1 host=localhost:%d hosts=1" % self.port, data)

    def test_plain_get_host_comes_from_the_uri(self):
        # A client's own Host would route the request to another site on the same CDN.
        for extra in (b"Host: attacker.example\r\n", b"host: attacker.example\r\nHOST: x.example\r\n", b""):
            data = self.request(b"GET http://LocalHost:%d/x HTTP/1.1\r\n%s\r\n" % (self.port, extra))
            self.assertIn(b"host=localhost:%d hosts=1" % self.port, data, extra)
            self.assertNotIn(b"attacker", data)

    def test_plain_get_other_is_403_and_log_has_no_path(self):
        data = self.request(b"GET http://other.invalid:%d/secret?token=abc HTTP/1.1\r\nHost: other.invalid\r\n\r\n"
                            % self.port)
        self.assertTrue(data.startswith(b"HTTP/1.1 403"), data)
        lines = self.log_lines()
        self.assertEqual(len(lines), 1)
        self.assertTrue(lines[0].endswith(" other.invalid:%d" % self.port), lines)
        self.assertNotIn("secret", lines[0])
        self.assertNotIn("token", lines[0])

    def bad_head(self, raw):
        """raw (with UP for the recording upstream's port) gets 400, is logged, and nothing
        reaches upstream."""
        if not getattr(self, "hub_is_upstream", False):
            self.start_proxy(hub="http://localhost:%d" % self.upstream.port)
            self.hub_is_upstream = True
        before = len(self.log_lines())
        data = self.request(raw.replace(b"UP", str(self.upstream.port).encode()))
        self.assertTrue(data.startswith(b"HTTP/1.1 400"), (raw, data))
        self.assertEqual(self.upstream.received(), [], raw)
        lines = self.log_lines()
        self.assertEqual(len(lines), before + 1, lines)
        self.assertTrue(lines[-1].endswith(" malformed-request"), lines)
        self.assertNotIn("evil", lines[-1])

    def test_bare_lf_heads_are_400_and_never_reach_upstream(self):
        for raw in (b"GET http://localhost:UP/a HTTP/1.1\nHost:evil.example\n\n\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/1.1\r\nX: y\nHost: evil.example\r\n\r\n",
                    b"GET http://localhost:UP/a\nHost:evil.example HTTP/1.1\r\n\r\n"):
            self.bad_head(raw)

    def test_bare_cr_nul_and_control_characters_are_400(self):
        for raw in (b"GET http://localhost:UP/a HTTP/1.1\r\nX: a\rHost: evil.example\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/1.1\r\nX: a\x00b\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/1.1\r\nX: a\x0bb\r\n\r\n",
                    b"GET http://localhost:UP/a\x7f HTTP/1.1\r\n\r\n"):
            self.bad_head(raw)

    def test_obs_fold_bad_names_methods_and_versions_are_400(self):
        for raw in (b"GET http://localhost:UP/a HTTP/1.1\r\nX: a\r\n Host: evil.example\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/1.1\r\nX: a\r\n\tHost: evil.example\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/1.1\r\nHost : evil.example\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/1.1\r\nX(y): z\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/1.1\r\nno colon\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/1.2\r\n\r\n",
                    b"GET http://localhost:UP/a HTTP/2.0\r\n\r\n",
                    b"GET http://localhost:UP/a http/1.1\r\n\r\n",
                    b"G(T http://localhost:UP/a HTTP/1.1\r\n\r\n",
                    b"GET  http://localhost:UP/a HTTP/1.1\r\n\r\n"):
            self.bad_head(raw)

    def test_transfer_encoding_and_bad_content_length_are_400(self):
        for raw in (b"POST http://localhost:UP/a HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
                    b"POST http://localhost:UP/a HTTP/1.1\r\ntransfer-encoding: identity\r\nContent-Length: 1\r\n\r\nx",
                    b"POST http://localhost:UP/a HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",
                    b"POST http://localhost:UP/a HTTP/1.1\r\nContent-Length: 1, 1\r\n\r\nx",
                    b"POST http://localhost:UP/a HTTP/1.1\r\nContent-Length: -1\r\n\r\n"):
            self.bad_head(raw)

    def test_one_request_per_connection_pipelined_bytes_never_reach_upstream(self):
        self.start_proxy(hub="http://localhost:%d" % self.upstream.port)
        up = self.upstream.port
        smuggled = b"GET http://localhost:%d/b HTTP/1.1\r\nHost: evil.example\r\n\r\n" % up
        with socket.create_connection(("127.0.0.1", self.proxy_port), timeout=5) as conn:
            conn.sendall(b"POST http://localhost:%d/a HTTP/1.1\r\nHost: evil.example\r\nX-Keep: 1\r\n"
                         b"Content-Length: 5\r\n\r\nhel" % up)
            time.sleep(0.2)
            conn.sendall(b"lo" + smuggled)
            time.sleep(0.2)
            conn.sendall(smuggled)
            data = read_all(conn)
        self.assertTrue(data.startswith(b"HTTP/1.1 200"), data)
        got = self.upstream.received()
        self.assertEqual(len(got), 1, got)
        head, _, body = got[0].partition(b"\r\n\r\n")
        self.assertEqual(body, b"hello")
        lines = head.split(b"\r\n")
        self.assertEqual(lines[0], b"POST /a HTTP/1.1")
        self.assertEqual([l for l in lines if l.lower().startswith(b"host:")], [b"Host: localhost:%d" % up])
        self.assertIn(b"X-Keep: 1", lines)
        self.assertIn(b"Content-Length: 5", lines)
        self.assertIn(b"Connection: close", lines)
        self.assertNotIn(b"evil", got[0])

    def test_post_with_a_body_is_forwarded_intact(self):
        payload = json.dumps({"note": "fixed it", "commits": ["abc"], "n": "\u00e9" * 3000}).encode()
        proxy_url = "http://127.0.0.1:%d" % self.proxy_port
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy_url}))
        request = urllib.request.Request("http://localhost:%d/api/watch/runs/r/outcome" % self.port, data=payload,
                                         headers={"Content-Type": "application/json"}, method="POST")
        with opener.open(request, timeout=5) as response:
            self.assertEqual(response.read(), b"posted=" + payload)
        if shutil.which("curl"):
            env = dict(os.environ, http_proxy=proxy_url, NO_PROXY="", no_proxy="")
            out = subprocess.run(["curl", "-s", "-H", "Content-Type: application/json", "--data-binary", "@-",
                                  "http://localhost:%d/api/conversations/mcp" % self.port],
                                 input=payload, env=env, capture_output=True, timeout=10).stdout
            self.assertEqual(out, b"posted=" + payload)
        self.assertEqual(self.log_lines(), [])

    def test_plain_get_to_a_tls_port_is_403(self):
        data = self.request(b"GET http://localhost:443/ HTTP/1.1\r\n\r\n")
        self.assertTrue(data.startswith(b"HTTP/1.1 403"), data)

    def test_allow_file_adds_hosts(self):
        self.allow.write_text("other.test\n")
        self.start_proxy(hub="", tls_port=False)
        # Listed, but port 8 isn't 443: refused before resolving.
        conn, head = self.connect("other.test:8")
        conn.close()
        self.assertTrue(head.startswith(b"HTTP/1.1 403"), head)
        self.assertEqual(len(self.log_lines()), 1)
        # Listed, allowed port, unresolvable: closed after the ClientHello, not a denial.
        conn, head = self.connect("other.test:443")
        with conn:
            self.assertTrue(head.startswith(b"HTTP/1.1 200"), head)
            conn.sendall(client_hello("other.test"))
            self.assertEqual(read_all(conn), b"")
        self.assertEqual(len(self.log_lines()), 1)

    def test_malformed_requests_are_400(self):
        self.assertTrue(self.request(b"NONSENSE\r\n\r\n").startswith(b"HTTP/1.1 400"))
        self.assertTrue(self.request(b"GET /relative HTTP/1.1\r\nHost: localhost\r\n\r\n").startswith(b"HTTP/1.1 400"))
        self.assertTrue(self.request(b"CONNECT bad host:443 HTTP/1.1\r\n\r\n").startswith(b"HTTP/1.1 400"))

    def test_resets_never_raise_in_the_proxy(self):
        # Clients reset before the 200, during the ClientHello and during a plain request:
        # no handler thread raises (an uncaught exception would print a traceback and, on
        # newer Pythons, import modules lazily).
        linger = struct.pack("ii", 1, 0)
        for _ in range(20):
            for raw in (b"CONNECT localhost:%d HTTP/1.1\r\n\r\n" % self.echo.port,
                        b"CONNECT localhost:%d HTTP/1.1\r\n\r\n\x16\x03\x01\x02\x00\x01" % self.echo.port,
                        b"GET http://localhost:%d/x HTTP/1.1\r\n\r\n" % self.port):
                conn = socket.create_connection(("127.0.0.1", self.proxy_port), timeout=5)
                conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, linger)
                conn.sendall(raw)
                conn.close()
        time.sleep(0.5)
        self.assertIsNone(self.proc.poll())
        self.assertTrue(self.request(b"GET http://localhost:%d/ok HTTP/1.1\r\n\r\n" % self.port).find(b"path=/ok") > 0)
        self.assertNotIn(b"Traceback", self.stderr.read_bytes())

    def test_running_out_of_files_does_not_end_the_proxy(self):
        # A hard limit the proxy can't raise: accept() fails with EMFILE once enough idle
        # clients hold descriptors. The proxy keeps going and serves again once they leave.
        def low_limit():
            resource.setrlimit(resource.RLIMIT_NOFILE, (48, 48))
        self.start_proxy(preexec=low_limit)
        idle = []
        try:
            for _ in range(80):
                idle.append(socket.create_connection(("127.0.0.1", self.proxy_port), timeout=5))
            time.sleep(0.5)
            self.assertIsNone(self.proc.poll(), "the proxy exited on EMFILE")
        finally:
            for conn in idle:
                conn.close()
        time.sleep(0.5)
        self.assertIsNone(self.proc.poll(), "the proxy exited on EMFILE")
        for _ in range(40):
            try:
                data = self.request(b"GET http://localhost:%d/after HTTP/1.1\r\n\r\n" % self.port)
            except OSError:
                data = b""
            if b"path=/after" in data:
                break
            time.sleep(0.1)
        self.assertIn(b"path=/after", data)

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
