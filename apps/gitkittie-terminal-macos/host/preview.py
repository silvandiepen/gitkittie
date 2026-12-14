"""Dev-server previews: find the local web servers a session started and proxy them to a paired device.

Detection prefers facts over text. A server counts when a process in the session's pane process tree
holds a listening TCP socket on a loopback or wildcard address. URLs seen in the pane's recent output
corroborate it (`seen`) and supply the address hint (the path the server printed). Output alone never
makes a port previewable: the proxy only reaches ports the process tree is listening on right now, and
only on 127.0.0.1 or ::1.
"""

import asyncio
import ipaddress
import re
import time
from dataclasses import dataclass
from urllib.parse import urlsplit

import psutil
from yarl import URL as URL_
from aiohttp import ClientError, ClientSession, ClientTimeout, DummyCookieJar, WSMsgType, web

# How long a detection result is reused. Inventory refreshes and a page's burst of asset requests share it.
CACHE_SECONDS = 3.0
# How much of the pane's scrollback is searched for the URLs a server printed.
SCROLLBACK_LINES = 2000
MAX_PREVIEWS = 8
MAX_REQUEST_BODY = 256 * 1024 * 1024
MAX_WEBSOCKET_MESSAGE = 16 * 1024 * 1024

ANSI = re.compile(r"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\)|[@-Z\\-_])")
URL = re.compile(
    r"(?:(?P<scheme>https?|tcp)://|(?<![\w.:/@-]))"
    r"(?P<host>localhost|127(?:\.\d{1,3}){3}|0\.0\.0\.0|\[::1?\]):(?P<port>\d{2,5})(?![\d.]*\d)"
    r"(?P<path>/[^\s\"'<>`)\]}]*)?",
    re.IGNORECASE,
)
# "Serving HTTP on 0.0.0.0 port 8000" (python -m http.server) names the port without a URL.
PORT_WORDS = re.compile(r"\bon\s+(?:0\.0\.0\.0|127\.0\.0\.1|localhost|::1?)\s+port\s+(?P<port>\d{2,5})\b", re.IGNORECASE)
LOOPBACK_NAMES = {"localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0", "[::]", "::"}
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection",
              "te", "trailer", "transfer-encoding", "upgrade"}
# Never forwarded to the dev server: the host's credential, and headers describing the device-to-host hop.
NOT_FORWARDED = HOP_BY_HOP | {"authorization", "host", "origin", "referer", "forwarded", "x-forwarded-for",
                              "x-forwarded-host", "x-forwarded-proto", "x-real-ip", "content-length",
                              "sec-websocket-key", "sec-websocket-version", "sec-websocket-extensions",
                              "sec-websocket-protocol", "sec-websocket-accept"}
SAFE_METHODS = {"GET", "HEAD", "OPTIONS"}


@dataclass(frozen=True)
class Listener:
    port: int
    # 127.0.0.1 or ::1: where the proxy connects. Never anything else.
    target: str
    # Bound to a wildcard address, so other machines on the network can reach it directly.
    exposed: bool
    name: str = ""


@dataclass(frozen=True)
class SeenURL:
    scheme: str
    port: int
    path: str


def listeners_from(connections, name="") -> list[Listener]:
    """Listening TCP sockets of one process, as psutil reports them, that a local proxy can reach."""
    found = []
    for connection in connections:
        if connection.status != psutil.CONN_LISTEN or not connection.laddr:
            continue
        try:
            address = ipaddress.ip_address(connection.laddr.ip.split("%", 1)[0])
        except ValueError:
            continue
        port = connection.laddr.port
        if not 0 < port < 65536:
            continue
        if address.is_unspecified:
            found.append(Listener(port, "127.0.0.1" if address.version == 4 else "::1", True, name))
        elif address.is_loopback:
            found.append(Listener(port, "::1" if address.version == 6 else "127.0.0.1", False, name))
    return found


def process_tree() -> dict[int, list[int]]:
    """Every process's children, from one pass over the process table.

    `Process.children()` scans the whole table on each call. Asking it once per session made the
    inventory slow enough that the app gave up on its own host and restarted it (GKTERM-058).
    """
    tree: dict[int, list[int]] = {}
    for process in psutil.process_iter(["ppid"]):
        parent = process.info.get("ppid")
        if parent is not None:
            tree.setdefault(parent, []).append(process.pid)
    return tree


def descendants(root_pid: int, tree: dict[int, list[int]]) -> list[int]:
    found, pending, seen = [], [root_pid], {root_pid}
    while pending:
        for child in tree.get(pending.pop(), ()):
            if child not in seen:
                seen.add(child)
                found.append(child)
                pending.append(child)
    return found


def listening_many(root_pids) -> dict[int, list[Listener]]:
    """`listening` for several process trees, sharing one look at the process table."""
    roots = list(dict.fromkeys(root_pids))
    if not roots:
        return {}
    tree = process_tree()
    return {pid: listening(pid, tree) for pid in roots}


def listening(root_pid: int, tree: dict[int, list[int]] | None = None) -> list[Listener]:
    """Listening loopback/wildcard TCP ports of a process and everything it started, one entry per port."""
    try:
        root = psutil.Process(root_pid)
    except psutil.Error:
        return []
    if tree is None:
        tree = process_tree()
    processes = [root]
    for pid in descendants(root_pid, tree):
        try:
            processes.append(psutil.Process(pid))
        except psutil.Error:
            continue
    ports: dict[int, Listener] = {}
    for process in processes:
        try:
            connections = process.net_connections(kind="tcp")
            name = process.name()
        except (psutil.Error, OSError):
            continue
        for listener in listeners_from(connections, name):
            known = ports.get(listener.port)
            # The same port often listens on both stacks: keep IPv4 and remember if either is exposed.
            if known is None:
                ports[listener.port] = listener
            elif listener.exposed and not known.exposed:
                ports[listener.port] = Listener(known.port, known.target, True, known.name)
    return sorted(ports.values(), key=lambda listener: listener.port)


def urls_in_output(text: str) -> list[SeenURL]:
    """Local server addresses printed in terminal output, oldest first."""
    seen = []
    for line in ANSI.sub("", text).splitlines():
        for match in URL.finditer(line):
            port = int(match["port"])
            if not 0 < port < 65536:
                continue
            scheme = (match["scheme"] or "http").lower()
            path = (match["path"] or "/").rstrip(".,;:!?'")
            seen.append(SeenURL("https" if scheme == "https" else "http", port, path or "/"))
        for match in PORT_WORDS.finditer(line):
            port = int(match["port"])
            if 0 < port < 65536:
                seen.append(SeenURL("http", port, "/"))
    return seen


def describe(found: list[Listener], seen: list[SeenURL]) -> list[dict]:
    """The inventory's `previews` for a session: {port, scheme, url_hint, title?, exposed, seen}."""
    latest = {url.port: url for url in seen}
    previews = []
    for listener in found:
        url = latest.get(listener.port)
        scheme = url.scheme if url else "http"
        entry = {"port": listener.port, "scheme": scheme,
                 "url_hint": f"{scheme}://localhost:{listener.port}{url.path if url else '/'}",
                 "exposed": listener.exposed, "seen": url is not None}
        if listener.name:
            entry["title"] = listener.name
        previews.append(entry)
    # Servers the output named come first: they are what the person just started.
    previews.sort(key=lambda entry: (not entry["seen"], entry["port"]))
    return previews[:MAX_PREVIEWS]


class Previews:
    """Per-host preview detection with a short cache, plus the reverse proxy."""

    def __init__(self, ttl=CACHE_SECONDS):
        self.ttl = ttl
        self.detected: dict[tuple, tuple[float, list[dict], dict[int, Listener]]] = {}
        self.client: ClientSession | None = None
        self.scanning = asyncio.Lock()

    @staticmethod
    def key(session):
        return session.socket, session.id, session.generation

    @staticmethod
    def detectable(session):
        return session.kind == "tmux" and not session.job_id and session.pane_pid

    def cached(self, session, now):
        found = self.detected.get(self.key(session))
        return found if found and now - found[0] < self.ttl else None

    async def for_session(self, tmux, session, *, fresh=False) -> tuple[list[dict], dict[int, Listener]]:
        if not self.detectable(session):
            return [], {}
        cached = None if fresh else self.cached(session, time.monotonic())
        if cached:
            return cached[1], cached[2]
        found = await asyncio.to_thread(listening, session.pane_pid)
        return await self.remember(tmux, session, found)

    async def for_sessions(self, tmux, sessions) -> list[tuple[list[dict], dict[int, Listener]]]:
        """`for_session` for a whole inventory: one look at the process table for every session.

        Concurrent inventories wait for the look in progress and then share its result from the cache,
        instead of each starting their own.
        """
        async with self.scanning:
            now = time.monotonic()
            missing = [session for session in sessions
                       if self.detectable(session) and not self.cached(session, now)]
            if missing:
                found = await asyncio.to_thread(listening_many, [session.pane_pid for session in missing])
                await asyncio.gather(*(self.remember(tmux, session, found.get(session.pane_pid, []))
                                       for session in missing), return_exceptions=True)
        now = time.monotonic()
        results = []
        for session in sessions:
            cached = self.cached(session, now) if self.detectable(session) else None
            results.append((cached[1], cached[2]) if cached else ([], {}))
        return results

    async def remember(self, tmux, session, found):
        seen = []
        if found and re.fullmatch(r"%[0-9]+", session.pane or ""):
            try:
                code, screen, _ = await tmux.run(session.socket, "capture-pane", "-p", "-J",
                                                 "-S", f"-{SCROLLBACK_LINES}", "-t", session.pane)
            except web.HTTPException:
                code, screen = 1, b""
            if code == 0:
                seen = urls_in_output(screen.decode("utf-8", errors="replace"))
        previews = describe(found, seen)
        allowed = {listener.port: listener for listener in found if listener.port in {p["port"] for p in previews}}
        now = time.monotonic()
        self.detected[self.key(session)] = (now, previews, allowed)
        for stale in [other for other, value in self.detected.items() if now - value[0] > 60]:
            del self.detected[stale]
        return previews, allowed

    def session(self) -> ClientSession:
        if self.client is None or self.client.closed:
            # No environment proxies, no cookie jar, no decoding: the dev server's bytes pass through untouched.
            self.client = ClientSession(auto_decompress=False, cookie_jar=DummyCookieJar(), trust_env=False,
                                        skip_auto_headers=("Accept-Encoding",),
                                        timeout=ClientTimeout(total=None, sock_connect=5))
        return self.client

    async def close(self):
        if self.client is not None:
            await self.client.close()

    async def proxy(self, request: web.Request, listener: Listener, scheme: str, key: str) -> web.StreamResponse:
        """Forward one request to a detected server. Callers have authenticated and authorized it."""
        port = listener.port
        raw = request.raw_path.split("?", 1)[0]
        prefix = re.match(r"/v1/preview/[^/]+/\d+", raw)
        tail = raw[prefix.end():] if prefix else ""
        path = tail if tail.startswith("/") else "/" + tail
        query = request.rel_url.raw_query_string
        authority = f"[{listener.target}]" if ":" in listener.target else listener.target
        base = f"{authority}:{port}{path}{'?' + query if query else ''}"
        upstream_origin = f"http://localhost:{port}"
        headers = {name: value for name, value in request.headers.items() if name.lower() not in NOT_FORWARDED}
        headers["Host"] = f"localhost:{port}"
        headers["Referer"] = upstream_origin + "/"
        if request.method not in SAFE_METHODS:
            headers["Origin"] = upstream_origin
        if request.headers.get("Upgrade", "").lower() == "websocket":
            return await self.proxy_websocket(request, ("wss" if scheme == "https" else "ws") + "://" + base,
                                              headers, upstream_origin)
        length = request.content_length
        if length is not None and length > MAX_REQUEST_BODY:
            raise web.HTTPRequestEntityTooLarge(max_size=MAX_REQUEST_BODY, actual_size=length)
        body = request.content if request.can_read_body else None
        if length is not None:
            headers["Content-Length"] = str(length)
        prepared = False
        try:
            async with self.session().request(
                request.method, URL_(("https://" if scheme == "https" else "http://") + base, encoded=True), headers=headers,
                data=body, allow_redirects=False, ssl=False, auto_decompress=False,
            ) as upstream:
                response = web.StreamResponse(status=upstream.status, reason=upstream.reason)
                for name, value in upstream.headers.items():
                    lowered = name.lower()
                    if lowered in HOP_BY_HOP or lowered == "set-cookie":
                        continue
                    if lowered == "location":
                        value = rewrite_location(value, port)
                    response.headers.add(name, value)
                response.headers["Cache-Control"] = upstream.headers.get("Cache-Control", "no-store")
                await response.prepare(request)
                prepared = True
                if request.method != "HEAD":
                    async for chunk in upstream.content.iter_any():
                        await response.write(chunk)
                await response.write_eof()
                return response
        except (ClientError, OSError) as error:
            if prepared:
                # The answer has started: the viewer went away or the server dropped mid-stream.
                raise
            raise web.HTTPBadGateway(text=f"Nothing answered on port {port} of the host.") from error
        except asyncio.TimeoutError as error:
            if prepared:
                raise
            raise web.HTTPGatewayTimeout(text=f"Port {port} did not answer in time.") from error

    async def proxy_websocket(self, request, url, headers, origin) -> web.StreamResponse:
        protocols = [item.strip() for item in request.headers.get("Sec-WebSocket-Protocol", "").split(",") if item.strip()]
        headers = {name: value for name, value in headers.items()
                   if name.lower() not in {"content-length", "referer", "accept-encoding"}}
        headers["Origin"] = origin
        try:
            upstream = await self.session().ws_connect(URL_(url, encoded=True), protocols=protocols, headers=headers, ssl=False, heartbeat=20, max_msg_size=MAX_WEBSOCKET_MESSAGE)
        except (ClientError, OSError, asyncio.TimeoutError) as error:
            raise web.HTTPBadGateway(text="The preview server did not accept the WebSocket.") from error
        downstream = web.WebSocketResponse(protocols=(upstream.protocol,) if upstream.protocol else (),
                                           heartbeat=20, max_msg_size=MAX_WEBSOCKET_MESSAGE)
        await downstream.prepare(request)

        async def pump(source, sink):
            async for message in source:
                if message.type == WSMsgType.TEXT:
                    await sink.send_str(message.data)
                elif message.type == WSMsgType.BINARY:
                    await sink.send_bytes(message.data)
                else:
                    break
            await sink.close()

        tasks = [asyncio.create_task(pump(downstream, upstream)), asyncio.create_task(pump(upstream, downstream))]
        try:
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            await asyncio.gather(upstream.close(), downstream.close(), return_exceptions=True)
        return downstream


def rewrite_location(value: str, port: int) -> str:
    """A redirect back to the dev server itself becomes a path on the preview's own origin.

    Relative and root-relative locations already are. Anything pointing elsewhere is left alone: the client
    decides whether to open it, and the host never follows it.
    """
    try:
        parts = urlsplit(value)
        hostname, target = parts.hostname, parts.port
    except ValueError:
        return value
    if parts.scheme in {"http", "https"} and hostname and hostname.lower() in {name.strip("[]") for name in LOOPBACK_NAMES} \
            and target == port:
        return (parts.path or "/") + (f"?{parts.query}" if parts.query else "") + (f"#{parts.fragment}" if parts.fragment else "")
    return value
