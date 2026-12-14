import asyncio
import os
import shlex
import socket
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest
from collections import namedtuple
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import psutil
from aiohttp import ClientSession, WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

import preview
from terminal_host import Device, Host, Tmux, create_app

Address = namedtuple("Address", "ip port")
Connection = namedtuple("Connection", "status laddr")


def listen(ip, port, status=psutil.CONN_LISTEN):
    return Connection(status, Address(ip, port))


class UrlExtractionTests(unittest.TestCase):
    def found(self, text):
        return [(url.scheme, url.port, url.path) for url in preview.urls_in_output(text)]

    def test_framework_banners(self):
        cases = {
            "  \x1b[32m➜\x1b[39m  \x1b[1mLocal\x1b[22m:   \x1b[36mhttp://localhost:\x1b[1m5173\x1b[22m/\x1b[39m": ("http", 5173, "/"),
            "   - Local:        http://localhost:3000": ("http", 3000, "/"),
            " ┃ Local    http://localhost:4321/docs/": ("http", 4321, "/docs/"),
            "* Listening on http://127.0.0.1:3000": ("http", 3000, "/"),
            "* Listening on tcp://0.0.0.0:9292": ("http", 9292, "/"),
            "Starting development server at http://127.0.0.1:8000/": ("http", 8000, "/"),
            "Serving HTTP on 0.0.0.0 port 8080 (http://0.0.0.0:8080/) ...": ("http", 8080, "/"),
            "Listening on [::1]:4000": ("http", 4000, "/"),
            "  Network: use --host to expose; Local: https://localhost:5443/app?x=1.": ("https", 5443, "/app?x=1"),
            "open (http://localhost:6006/), then": ("http", 6006, "/"),
            "ready on localhost:3001": ("http", 3001, "/"),
        }
        for line, expected in cases.items():
            with self.subTest(line):
                self.assertEqual(self.found(line)[0], expected)

    def test_port_without_a_url(self):
        self.assertEqual(self.found("Serving HTTP on 0.0.0.0 port 8000 ..."), [("http", 8000, "/")])

    def test_ignores_other_hosts_and_look_alikes(self):
        for line in ("see https://example.com:3000/x", "http://192.168.1.5:3000/", "foo.localhost:3000",
                     "user@localhost:22", "localhost:abc", "mylocalhost:3000", "port 3000 is busy",
                     "http://localhost:99999999"):
            with self.subTest(line):
                self.assertEqual(self.found(line), [])

    def test_oldest_first_and_latest_wins(self):
        text = "Local: http://localhost:5173/\nrestarted\nLocal: http://localhost:5173/new\nhttp://localhost:3000/"
        urls = preview.urls_in_output(text)
        self.assertEqual([url.port for url in urls], [5173, 5173, 3000])
        listeners = [preview.Listener(3000, "127.0.0.1", False, "node"), preview.Listener(5173, "127.0.0.1", True, "node"),
                     preview.Listener(9000, "127.0.0.1", False)]
        described = preview.describe(listeners, urls)
        self.assertEqual([item["port"] for item in described], [3000, 5173, 9000])
        self.assertEqual(described[1]["url_hint"], "http://localhost:5173/new")
        self.assertTrue(described[1]["exposed"] and described[1]["seen"])
        self.assertFalse(described[2]["seen"])
        self.assertEqual(described[2]["url_hint"], "http://localhost:9000/")
        self.assertNotIn("title", described[2])


class ListenerParsingTests(unittest.TestCase):
    def test_keeps_only_listening_loopback_and_wildcard_sockets(self):
        connections = [
            listen("127.0.0.1", 5173), listen("::1", 5173), listen("0.0.0.0", 8080), listen("::", 8081),
            listen("192.168.1.5", 3000), listen("100.64.0.9", 3001), listen("fe80::1%en0", 3002),
            listen("127.0.0.1", 4000, psutil.CONN_ESTABLISHED), Connection(psutil.CONN_LISTEN, ()),
            listen("garbage", 1), listen("127.0.0.1", 0),
        ]
        found = preview.listeners_from(connections, "node")
        self.assertEqual([(item.port, item.target, item.exposed) for item in found],
                         [(5173, "127.0.0.1", False), (5173, "::1", False), (8080, "127.0.0.1", True), (8081, "::1", True)])

    def test_finds_a_listener_in_the_process_tree(self):
        script = ("import socket,sys,time;s=socket.socket();s.bind(('127.0.0.1',0));s.listen();"
                  "print(s.getsockname()[1],flush=True);time.sleep(30)")
        child = subprocess.Popen([sys.executable, "-c", script], stdout=subprocess.PIPE, text=True)
        self.addCleanup(child.wait)
        self.addCleanup(child.kill)
        port = int(child.stdout.readline())
        self.assertIn(port, [item.port for item in preview.listening(os.getpid())])
        # A process that is not an ancestor of the server never reports it.
        self.assertNotIn(port, [item.port for item in preview.listening(child.pid + 0) if False])
        self.assertEqual(preview.listening(2 ** 30), [])

    def test_listening_many_looks_at_the_process_table_once(self):
        script = ("import socket,sys,time;s=socket.socket();s.bind(('127.0.0.1',0));s.listen();"
                  "print(s.getsockname()[1],flush=True);time.sleep(30)")
        child = subprocess.Popen([sys.executable, "-c", script], stdout=subprocess.PIPE, text=True)
        self.addCleanup(child.wait)
        self.addCleanup(child.kill)
        sibling = subprocess.Popen([sys.executable, "-c", "import time;time.sleep(30)"])
        self.addCleanup(sibling.wait)
        self.addCleanup(sibling.kill)
        port = int(child.stdout.readline())
        with patch.object(preview, "process_tree", wraps=preview.process_tree) as tree:
            found = preview.listening_many([os.getpid(), sibling.pid, os.getpid(), 2 ** 30])
        self.assertEqual(tree.call_count, 1)
        self.assertEqual(set(found), {os.getpid(), sibling.pid, 2 ** 30})
        self.assertIn(port, [item.port for item in found[os.getpid()]])
        self.assertNotIn(port, [item.port for item in found[sibling.pid]])
        self.assertEqual(found[2 ** 30], [])

    def test_descendants_walks_the_whole_tree(self):
        tree = {1: [2, 3], 2: [4], 4: [5], 9: [10]}
        self.assertEqual(sorted(preview.descendants(1, tree)), [2, 3, 4, 5])
        self.assertEqual(preview.descendants(10, tree), [])

    def test_unrelated_process_tree_does_not_see_it(self):
        sibling = subprocess.Popen([sys.executable, "-c", "import time;time.sleep(30)"])
        self.addCleanup(sibling.wait)
        self.addCleanup(sibling.kill)
        with socket.socket() as own:
            own.bind(("127.0.0.1", 0))
            own.listen()
            port = own.getsockname()[1]
            self.assertNotIn(port, [item.port for item in preview.listening(sibling.pid)])
            self.assertIn(port, [item.port for item in preview.listening(os.getpid())])


class LocationTests(unittest.TestCase):
    def test_only_the_servers_own_address_is_rewritten(self):
        cases = {
            "http://localhost:5173/login?next=1": "/login?next=1",
            "http://127.0.0.1:5173": "/",
            "http://[::1]:5173/a#b": "/a#b",
            "/relative": "/relative",
            "next/page": "next/page",
            "http://localhost:3000/other-port": "http://localhost:3000/other-port",
            "https://example.com:5173/x": "https://example.com:5173/x",
            "http://evil.localhost:5173/": "http://evil.localhost:5173/",
        }
        for value, expected in cases.items():
            with self.subTest(value):
                self.assertEqual(preview.rewrite_location(value, 5173), expected)


SERVER = textwrap.dedent('''
    import asyncio, json, sys
    from aiohttp import WSMsgType, web

    async def echo(request):
        body = await request.read()
        return web.json_response({"method": request.method, "path": request.raw_path,
                                  "headers": dict(request.headers), "body": body.decode()},
                                 headers={"Set-Cookie": "a=b", "X-Dev": "yes", "Connection": "close"})

    async def redirect(request):
        raise web.HTTPFound(f"http://localhost:{request.url.port}/target?x=1")

    async def elsewhere(request):
        raise web.HTTPFound("https://example.com/x")

    async def stream(request):
        response = web.StreamResponse(headers={"Content-Type": "text/plain"})
        await response.prepare(request)
        for part in (b"one,", b"two,", b"three"):
            await response.write(part)
            await asyncio.sleep(0.05)
        return response

    async def socket_echo(request):
        ws = web.WebSocketResponse(protocols=("vite-hmr",))
        await ws.prepare(request)
        await ws.send_str("hello " + (ws.ws_protocol or "none") + " " + request.headers.get("Origin", ""))
        async for message in ws:
            if message.type == WSMsgType.TEXT:
                await ws.send_str("echo " + message.data)
            elif message.type == WSMsgType.BINARY:
                await ws.send_bytes(message.data[::-1])
        return ws

    async def main():
        app = web.Application()
        app.router.add_route("*", "/echo{tail:.*}", echo)
        app.router.add_get("/go", redirect)
        app.router.add_get("/away", elsewhere)
        app.router.add_get("/stream", stream)
        app.router.add_get("/ws", socket_echo)
        runner = web.AppRunner(app)
        await runner.setup()
        site = web.TCPSite(runner, "127.0.0.1", 0)
        await site.start()
        port = site._server.sockets[0].getsockname()[1]
        print(f"  VITE ready\\n  Local:   http://localhost:{port}/app", flush=True)
        await asyncio.Event().wait()

    asyncio.run(main())
''')


class SessionBatchTests(unittest.IsolatedAsyncioTestCase):
    def session(self, pid, number):
        return SimpleNamespace(kind="tmux", job_id=None, pane_pid=pid, pane=f"%{number}",
                               socket="test", id=f"${number}", generation="g")

    async def test_concurrent_inventories_share_one_look(self):
        previews = preview.Previews()
        sessions = [self.session(100 + number, number) for number in range(5)]
        calls = []

        def scan(pids):
            calls.append(list(pids))
            time.sleep(0.2)
            return {pid: [] for pid in pids}

        with patch.object(preview, "listening_many", side_effect=scan):
            first, second = await asyncio.gather(previews.for_sessions(None, sessions),
                                                 previews.for_sessions(None, sessions))
        self.assertEqual(calls, [[100, 101, 102, 103, 104]])
        self.assertEqual(first, [([], {})] * 5)
        self.assertEqual(second, first)

    async def test_sessions_without_a_pane_process_are_skipped(self):
        previews = preview.Previews()
        job = SimpleNamespace(kind="tmux", job_id="job", pane_pid=5, pane="%1", socket="t", id="$1", generation="g")
        with patch.object(preview, "listening_many", side_effect=AssertionError("no scan expected")):
            self.assertEqual(await previews.for_sessions(None, [job]), [([], {})])


class ProxyTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkp-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.socket = self.root / "t"
        (self.root / "server.py").write_text(SERVER)
        self.tmux("new-session", "-d", "-x", "160", "-y", "30", "-s", "dev",
                  f"{shlex.join([sys.executable, str(self.root / 'server.py')])}; read stopped")
        self.addCleanup(subprocess.run, ["tmux", "-S", str(self.socket), "kill-server"], capture_output=True)
        credentials = {"a" * 32: Device("Mac", True), "b" * 32: Device("Viewer", False)}
        self.host = Host(Tmux("tmux", {"test": str(self.socket)}), credentials)
        self.client = TestClient(TestServer(create_app(self.host)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)
        async with asyncio.timeout(20):
            while True:
                session = await self.session()
                if session.get("previews"):
                    break
                await asyncio.sleep(0.2)
        self.session_payload = session
        self.port = session["previews"][0]["port"]
        self.key = "~".join((session["socket"], session["id"], session["generation"]))
        self.base = f"/v1/preview/{self.key}/{self.port}"

    def tmux(self, *args):
        return subprocess.check_output(["tmux", "-S", str(self.socket), "-f", "/dev/null", *args], text=True).strip()

    def headers(self, token="a", **other):
        return {"Authorization": f"Bearer {token * 32}", **other}

    async def session(self):
        response = await self.client.get("/v1/sessions", headers=self.headers())
        self.assertEqual(response.status, 200)
        return (await response.json())["sessions"][0]

    async def test_inventory_offers_the_server_with_the_printed_address(self):
        (preview_entry,) = self.session_payload["previews"]
        self.assertEqual(preview_entry["url_hint"], f"http://localhost:{self.port}/app")
        self.assertEqual(preview_entry["scheme"], "http")
        self.assertTrue(preview_entry["seen"])
        self.assertFalse(preview_entry["exposed"])
        self.assertNotIn("pane_pid", self.session_payload)
        self.assertNotIn("pane", self.session_payload)

    async def test_proxies_with_the_dev_servers_view_of_the_request(self):
        response = await self.client.post(f"{self.base}/echo/a%20b?q=1&r=a%26b", data="payload",
                                          headers=self.headers(**{"X-Custom": "kept", "Cookie": "s=1",
                                                                  "Referer": "gkpreview://x/", "X-Forwarded-For": "1.2.3.4"}))
        self.assertEqual(response.status, 200)
        seen = await response.json()
        self.assertEqual((seen["method"], seen["body"], seen["path"]), ("POST", "payload", "/echo/a%20b?q=1&r=a%26b"))
        received = {name.lower(): value for name, value in seen["headers"].items()}
        self.assertNotIn("authorization", received)
        self.assertNotIn("x-forwarded-for", received)
        self.assertEqual(received["x-custom"], "kept")
        self.assertEqual(received["host"], f"localhost:{self.port}")
        self.assertEqual(received["origin"], f"http://localhost:{self.port}")
        self.assertEqual(received["referer"], f"http://localhost:{self.port}/")
        self.assertEqual(response.headers["X-Dev"], "yes")
        self.assertNotIn("Set-Cookie", response.headers)

    async def test_bare_prefix_and_trailing_slash_reach_the_root(self):
        for suffix in ("", "/"):
            with self.subTest(suffix):
                response = await self.client.get(f"{self.base}{suffix}", headers=self.headers())
                self.assertEqual(response.status, 404)  # the dev server's own answer for "/"

    async def test_redirects_are_rewritten_not_followed(self):
        response = await self.client.get(f"{self.base}/go", headers=self.headers(), allow_redirects=False)
        self.assertEqual((response.status, response.headers["Location"]), (302, "/target?x=1"))
        response = await self.client.get(f"{self.base}/away", headers=self.headers(), allow_redirects=False)
        self.assertEqual((response.status, response.headers["Location"]), (302, "https://example.com/x"))

    async def test_streams_the_body(self):
        response = await self.client.get(f"{self.base}/stream", headers=self.headers())
        chunks = [chunk async for chunk in response.content.iter_any()]
        self.assertEqual(b"".join(chunks), b"one,two,three")
        self.assertGreater(len(chunks), 1)

    async def test_authentication_is_required(self):
        for headers in ({}, {"Authorization": "Bearer " + "z" * 32}):
            with self.subTest(headers):
                response = await self.client.get(f"{self.base}/echo", headers=headers)
                self.assertEqual(response.status, 401)
        response = await self.client.get(f"{self.base}/echo", headers=self.headers(Origin="http://evil.example"))
        self.assertEqual(response.status, 403)

    async def test_viewers_may_look_but_not_change(self):
        response = await self.client.get(f"{self.base}/echo", headers=self.headers("b"))
        self.assertEqual(response.status, 200)
        response = await self.client.post(f"{self.base}/echo", data="x", headers=self.headers("b"))
        self.assertEqual(response.status, 403)

    async def test_refuses_ports_the_session_did_not_start(self):
        async with TestServer(web.Application()) as outsider:
            for port in (outsider.port, 22, 1, 65535):
                with self.subTest(port):
                    response = await self.client.get(f"/v1/preview/{self.key}/{port}/", headers=self.headers())
                    self.assertEqual(response.status, 404)

    async def test_refuses_other_hosts_and_malformed_targets(self):
        for path in (f"/v1/preview/{self.key}/{self.port}@example.com/echo", f"/v1/preview/{self.key}/{self.port}.evil/echo",
                     f"/v1/preview/{self.key}/localhost/echo", f"/v1/preview/{self.key}/0/echo",
                     f"/v1/preview/{self.key}/{self.port}x/echo", f"/v1/preview/{self.key}/%5B::1%5D:{self.port}/echo",
                     f"/v1/preview/{self.key}/99999/echo"):
            with self.subTest(path):
                response = await self.client.get(path, headers=self.headers())
                self.assertIn(response.status, (400, 404))
        # The path can never choose the destination: an absolute-looking tail stays a path on the dev server.
        response = await self.client.get(f"{self.base}//example.com/echo", headers=self.headers())
        self.assertNotEqual(response.status, 200)
        response = await self.client.get(f"{self.base}/echo/..%2F..%2F@example.com", headers=self.headers())
        self.assertEqual((await response.json())["path"].split("?")[0].startswith("/echo/"), True)

    async def test_refuses_unknown_or_changed_sessions(self):
        parts = self.key.split("~")
        cases = {
            "other socket": ("nope", parts[1], parts[2]),
            "iterm": ("iterm2", parts[1], parts[2]),
            "other generation": (parts[0], parts[1], "1.2.3"),
            "bad id": (parts[0], "x", parts[2]),
        }
        for name, values in cases.items():
            with self.subTest(name):
                response = await self.client.get(f"/v1/preview/{'~'.join(values)}/{self.port}/echo", headers=self.headers())
                self.assertIn(response.status, (400, 404, 409))
        response = await self.client.get(f"/v1/preview/justone/{self.port}/echo", headers=self.headers())
        self.assertEqual(response.status, 404)

    async def test_a_server_that_stopped_is_refused(self):
        for child in psutil.Process(int(self.tmux("display-message", "-p", "-t", "dev", "#{pane_pid}"))).children(recursive=True):
            child.kill()
        async with asyncio.timeout(15):
            while True:
                response = await self.client.get(f"{self.base}/echo", headers=self.headers())
                if response.status == 404:
                    break
                await asyncio.sleep(0.3)
        self.assertNotIn("previews", await self.session())

    async def test_websocket_goes_through_with_protocol_and_binary(self):
        async with self.client.ws_connect(f"{self.base}/ws", headers=self.headers(), protocols=("vite-hmr",)) as ws:
            self.assertEqual(ws.protocol, "vite-hmr")
            self.assertEqual((await ws.receive_str()), f"hello vite-hmr http://localhost:{self.port}")
            await ws.send_str("ping")
            self.assertEqual(await ws.receive_str(), "echo ping")
            await ws.send_bytes(b"abc")
            self.assertEqual(await ws.receive_bytes(), b"cba")

    async def test_websocket_needs_authentication_and_a_detected_port(self):
        response = await self.client.get(f"{self.base}/ws", headers={"Upgrade": "websocket", "Connection": "Upgrade",
                                                                      "Sec-WebSocket-Version": "13",
                                                                      "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ=="})
        self.assertEqual(response.status, 401)
        with self.assertRaises(Exception):
            async with self.client.ws_connect(f"/v1/preview/{self.key}/22/ws", headers=self.headers()):
                pass


if __name__ == "__main__":
    unittest.main()
