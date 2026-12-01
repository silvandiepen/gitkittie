"""Authenticated terminal sessions on a single user-owned tmux host."""

import argparse
import asyncio
import codecs
import errno
import fcntl
import hashlib
import hmac
import ipaddress
import json
import os
import pty
import re
import secrets
import shlex
import signal
import socket
import ssl
import stat
import struct
import sys
import termios
import tempfile
import time
from contextlib import aclosing
from dataclasses import asdict, dataclass
from pathlib import Path
from urllib.parse import urlsplit

from aiohttp import WSMsgType, web
import psutil
from codex_runtime_activity import RESUME_ID, codex_home, resumed_codex_state, resumed_conversation
import job_sandbox
import tmux_arguments
from agent_launch import MODEL
from native_restart import NativeRestarts
from new_sessions import HOME_DESTINATION, LOGIN_PREFIX, NewSessions, PROJECT_ID, load_projects
from pane_restart import PaneRestarts
from project_jobs import JOB_PREFIX, MAX_PATCH, MAX_TASK, ProjectJobs, load_job_profiles
import conversations
from report_codex_activity import PROCESS_COMMANDS, agent_on_terminal, process_details
from terminal_pairing import DEVICE_PREFIX, SECRET, PairingStore, SessionAccess, certificate_pin, host_name

MAX_IMAGE = 8 * 1024 * 1024
MAX_IMAGE_CACHE = 64 * 1024 * 1024

SESSION_ID = re.compile(r"\$[0-9]+")
TOKEN = re.compile(r"[A-Za-z0-9_-]{32,256}")
AGENT_REPORT = re.compile(
    r"([0-9]{1,12}):(running|waiting-for-input|needs-attention|done|idle)"
    r"(?::(claude|codex|gemini|opencode)(?::([0-9]{1,3}):([0-9]{1,3}))?)?"
)
AGENT_COMMANDS = {
    **{command: agent for agent, commands in PROCESS_COMMANDS.items() for command in commands},
    "gemini": "gemini", "opencode": "opencode",
}
# The format's substitutions remove delimiters from the display name before tmux
# writes its records. Actions use the ids and generation fields, never the name.
FORMAT = "\t".join((
    "#{session_id}", "#{pid}", "#{start_time}", "#{session_created}",
    "#{session_windows}", "#{session_attached}", "#{s/[\x01-\x1f\x7f]/ /g:session_name}",
    "#{s/[\x01-\x1f\x7f]/ /g:@gitkittie_label}", "#{s/[\x01-\x1f\x7f]/ /g:@gitkittie_project}",
    "#{s/[\x01-\x1f\x7f]/ /g:@gitkittie_agent_state}",
    "#{s/[\x01-\x1f\x7f]/ /g:pane_current_command}",
    "#{pane_tty}", "#{pane_pid}", "#{pane_id}", "#{session_activity}",
))


AGENT_STATES = {"running", "waiting-for-input", "needs-attention", "done", "idle"}
SUBAGENT_STATES = AGENT_STATES | {"queued", "failed", "cancelled"}


def agent_roster(report, detected, terminal="", *, allow_bound_age=False):
    try:
        body = json.loads(report)
    except (ValueError, RecursionError):
        return None
    if not isinstance(body, dict) or type(body.get("timestamp")) is not int:
        return None
    timestamp = body["timestamp"]
    if not 0 <= timestamp <= 999_999_999_999:
        return None
    name, state = body.get("agent"), body.get("state")
    age = time.time() - timestamp
    if (not isinstance(name, str) or name not in AGENT_COMMANDS.values()
            or (detected and detected != name)
            or not isinstance(state, str) or state not in AGENT_STATES
            or age < 0):
        return None
    process = body.get("process")
    bound = process is not None and name in PROCESS_COMMANDS and bool(terminal)
    # Claude Code does not emit Stop when the user interrupts a turn.
    durable = bound and allow_bound_age and (name != "claude" or state != "running")
    if age >= 120 and not durable:
        return None
    if bound:
        pid = process.get("pid") if isinstance(process, dict) else None
        if type(pid) is not int or not 1 < pid <= 2**31 - 1:
            return None
        details = process_details(pid)
        if not agent_on_terminal(details, name, terminal) or not details.foreground or details.started != process.get("started"):
            return None
    rows = body.get("subagents")
    if not isinstance(rows, list) or len(rows) > 32:
        return None
    roster = []
    seen = set()
    for row in rows:
        if not isinstance(row, dict):
            return None
        identity, label, activity = row.get("id"), row.get("name"), row.get("state")
        if (not isinstance(identity, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,80}", identity)
                or identity in seen
                or not isinstance(label, str) or not label.strip() or len(label) > 80 or not label.isprintable()
                or not isinstance(activity, str) or activity not in SUBAGENT_STATES):
            return None
        seen.add(identity)
        entry = {"id": identity, "name": label.strip(), "state": activity}
        # Optional facts: one that fails validation is dropped, never the row.
        task, model, started, parent = (row.get(key) for key in ("task", "model", "started", "parent"))
        if isinstance(task, str) and len(task) <= 80 and task.strip() and task.isprintable():
            entry["task"] = task.strip()
        if isinstance(model, str) and MODEL.fullmatch(model):
            entry["model"] = model
        if type(started) is int and 0 <= started <= 999_999_999_999:
            entry["started"] = started
        if isinstance(parent, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,80}", parent):
            entry["parent"] = parent
        roster.append(entry)
    return {
        "agent_name": name,
        "agent_state": state,
        "subagents_working": sum(row["state"] == "running" for row in roster),
        "subagents_done": sum(row["state"] == "done" for row in roster),
        "subagent_roster": roster,
    }


def agent_activity(report, foreground="", terminal=""):
    detected = AGENT_COMMANDS.get(foreground)
    if isinstance(report, str) and report.startswith("{") and len(report.encode("utf-8", errors="replace")) <= 8192:
        return agent_roster(report, detected, terminal, allow_bound_age=True) or {"agent_name": detected}
    match = AGENT_REPORT.fullmatch(report) if isinstance(report, str) else None
    if match is None or not 0 <= time.time() - int(match[1]) < 120:
        return {"agent_name": detected}
    name, working, done = match[3], match[4], match[5]
    if name and detected and name != detected:
        return {"agent_name": detected}
    return {
        "agent_name": name or detected,
        "agent_state": match[2],
        "subagents_working": int(working) if working is not None else None,
        "subagents_done": int(done) if done is not None else None,
    }


def codex_screen_state(output: bytes) -> str | None:
    # Only inspect the visible prompt area and return a state, never screen text.
    lines = [line.strip() for line in output.decode("utf-8", errors="replace").splitlines() if line.strip()][-10:]
    if any(re.fullmatch(r"[•◦]\s+(?:Working|Thinking|Reconnecting[^()]*)\s+\([^)]*\besc to interrupt\)", line)
           for line in lines):
        return "running"
    if any(re.fullmatch(r"›\s+Ask Codex to do anything", line) for line in lines):
        return "idle"
    return None


def claude_foreground(pane_pid, terminal):
    try:
        pane = psutil.Process(pane_pid)
        candidates = [pane, *pane.children(recursive=True)]
    except psutil.Error:
        return False
    return any((details := process_details(process.pid)) and details.foreground
               and agent_on_terminal(details, "claude", terminal) for process in candidates)


def claude_screen_state(output: bytes) -> str | None:
    lines = [line.strip() for line in output.decode("utf-8", errors="replace").splitlines() if line.strip()][-10:]
    for index in range(len(lines) - 2, 1, -1):
        if (re.fullmatch(r"─{4,}", lines[index]) and lines[index - 1].startswith("❯")
                and re.fullmatch(r"─{4,}", lines[index - 2])):
            footer = " ".join(lines[index + 1:])
            if re.search(r"(?:^|·\s+)esc to interrupt(?:\s*·|$)", footer):
                return "running"
            if "? for shortcuts" in footer or (footer.startswith("⏵") and "shift+tab" in footer):
                return "idle"
            break
    return None


def reconcile_codex_activity(activity, runtime, report):
    state = activity.get("agent_state")
    if runtime is None or runtime.state == "unavailable" or state in {"waiting-for-input", "needs-attention"}:
        return
    if state is None:
        activity["agent_state"] = runtime.state
        return
    if runtime.timestamp is None:
        return
    # Hook times use whole seconds. Keep the explicit report when the two
    # sources cannot be ordered, including while a new turn is starting.
    if report.startswith("{"):
        reported = json.loads(report)["timestamp"]
    else:
        reported = int(report.split(":", 1)[0])
    if runtime.timestamp >= reported + 1:
        activity["agent_state"] = runtime.state


@dataclass(frozen=True)
class Session:
    socket: str
    id: str
    generation: str
    name: str
    windows: int
    clients: int
    kind: str = "tmux"
    project: str = ""
    backend_name: str = ""
    job_id: str | None = None
    agent_state: str | None = None
    agent_name: str | None = None
    subagents_working: int | None = None
    subagents_done: int | None = None
    subagent_roster: list[dict[str, str | int]] | None = None
    last_used_at: int | None = None
    codex_conversation: tuple[str, Path] | None = None

    def payload(self):
        body = asdict(self)
        del body["codex_conversation"]
        if self.kind == "tmux" and self.agent_name in conversations.AGENTS:
            body["conversation"] = True
        return body


@dataclass(frozen=True)
class Device:
    name: str
    control: bool
    restart: bool = False
    projects: frozenset[str] = frozenset()
    jobs: frozenset[str] = frozenset()
    observe_jobs: frozenset[str] = frozenset()
    shell: bool = False
    paired_id: str | None = None
    paired_name: str | None = None
    manage_host: bool = False
    close_sessions: bool = False

    @property
    def session_destinations(self):
        return self.projects | {HOME_DESTINATION} if self.shell else self.projects


class Tmux:
    def __init__(self, executable: str, sockets: dict[str, str | None], config: Path | None = None):
        self.executable = executable
        self.sockets = sockets
        self.config = config

    def command(self, socket: str, *args: str, allow_start=False) -> list[str]:
        path = self.sockets[socket]
        options = ["-f", str(self.config)] if allow_start and self.config else []
        # GUI launches can lack a UTF-8 locale. tmux otherwise replaces the
        # tab separators in its output, which makes the inventory unreadable.
        return [self.executable, "-u", *([] if allow_start else ["-N"]), *options,
                *(["-S", path] if path else []), *args]

    async def run(self, socket: str, *args: str, allow_start=False) -> tuple[int, bytes, bytes]:
        env = {key: value for key, value in os.environ.items()
               if key not in {"TMUX", "TMUX_PANE", "ITERM2_COOKIE", "ITERM2_KEY"}}
        try:
            process = await asyncio.create_subprocess_exec(
                *self.command(socket, *args, allow_start=allow_start), env=env,
                stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
        except OSError as error:
            raise web.HTTPServiceUnavailable(text=f"Could not start tmux for {socket}.") from error
        try:
            out, err = await asyncio.wait_for(process.communicate(), timeout=5)
        except TimeoutError:
            if process.returncode is None:
                process.kill()
            await process.wait()
            raise web.HTTPServiceUnavailable(text=f"tmux did not reply for {socket}")
        return process.returncode, out, err

    async def sessions(self, socket: str, *, read_activity: bool = False) -> list[Session]:
        status, out, err = await self.run(socket, "list-sessions", "-F", FORMAT)
        if status:
            if b"no server running" in err or b"No such file or directory" in err:
                path = self.sockets[socket]
                if path is None:
                    return []
                # Older tmux also says "no server running" for an invalid file at the socket path.
                try:
                    mode = os.stat(path).st_mode
                except FileNotFoundError:
                    return []
                except OSError as error:
                    raise web.HTTPServiceUnavailable(text=f"tmux socket is unavailable for {socket}") from error
                if stat.S_ISSOCK(mode):
                    return []
            raise web.HTTPServiceUnavailable(text=f"tmux could not list sessions for {socket}")
        result = []
        for line in out.decode("utf-8", errors="replace").rstrip("\n").split("\n") if out else []:
            fields = line.split("\t")
            if len(fields) != 15:
                raise web.HTTPServiceUnavailable(text=f"tmux returned an invalid listing for {socket}")
            (identity, pid, started, created, windows, clients, backend_name, label, project,
             report, foreground, terminal, pane_pid, pane, last_activity) = fields
            if not SESSION_ID.fullmatch(identity) or not all(s.isascii() and s.isdecimal() for s in fields[1:6]):
                raise web.HTTPServiceUnavailable(text=f"tmux returned an invalid listing for {socket}")
            job = backend_name.removeprefix(JOB_PREFIX) if backend_name.startswith(JOB_PREFIX) else None
            ordinary_pane = not job and not backend_name.startswith(LOGIN_PREFIX)
            if (read_activity and ordinary_pane and pane_pid.isdecimal()
                    and (foreground in {"node", "bun"} or re.fullmatch(r"\d+\.\d+\.\d+", foreground))
                    and await asyncio.to_thread(claude_foreground, int(pane_pid), terminal)):
                foreground = "claude"
            if report.startswith("{"):
                activity = await asyncio.to_thread(agent_activity, report, foreground, terminal)
            else:
                activity = agent_activity(report, foreground)
            screen_state = {"codex": codex_screen_state, "claude": claude_screen_state}.get(AGENT_COMMANDS.get(foreground))
            conversation = None
            if read_activity and ordinary_pane and screen_state:
                runtime = None
                if foreground == "codex" and pane_pid.isdecimal():
                    tracked = await asyncio.to_thread(resumed_conversation, int(pane_pid), terminal)
                    runtime = await asyncio.to_thread(resumed_codex_state, tracked)
                    if re.fullmatch(r"gitkittie-[0-9a-f]{32}", backend_name):
                        conversation = tracked
                        # A validated process-bound hook can report a newer conversation than argv.
                        if report.startswith("{") and activity.get("agent_name") == "codex" and "subagent_roster" in activity:
                            body = json.loads(report)
                            thread, process = body.get("session"), body.get("process")
                            if process and isinstance(thread, str) and RESUME_ID.fullmatch(thread):
                                if (home := await asyncio.to_thread(codex_home, process["pid"])) is not None:
                                    conversation = thread, home
                    reconcile_codex_activity(activity, runtime, report)
                if activity.get("agent_state") is None and re.fullmatch(r"%[0-9]+", pane):
                    try:
                        code, screen, _ = await self.run(socket, "capture-pane", "-p", "-t", pane)
                    except web.HTTPServiceUnavailable:
                        code, screen = 1, b""
                    if code == 0 and (state := screen_state(screen)) is not None:
                        if state != "idle" or runtime is None:
                            activity["agent_state"] = state
            if activity.get("subagents_working") and activity.get("agent_state") not in {"waiting-for-input", "needs-attention"}:
                activity["agent_state"] = "running"
            result.append(Session(socket, identity, f"{pid}.{started}.{created}", label or backend_name,
                                  int(windows), int(clients), kind="login" if backend_name.startswith(LOGIN_PREFIX) else "tmux",
                                  project=project, backend_name=backend_name,
                                  job_id=job, last_used_at=int(last_activity) if last_activity.isdecimal() else None,
                                  codex_conversation=conversation, **activity))
        return result

    async def resolve(self, socket: str, identity: str, generation: str, *, read_activity: bool = False) -> Session:
        if socket not in self.sockets or not SESSION_ID.fullmatch(identity):
            raise web.HTTPBadRequest(text="Invalid session")
        for session in await self.sessions(socket, read_activity=read_activity):
            if session.id == identity and session.generation == generation:
                return session
        raise web.HTTPConflict(text="This session changed. Refresh the session list.")


class Host:
    def __init__(self, tmux: Tmux, credentials: dict[str, Device], native=None, *, restart_db=None, projects=None,
                 job_profiles=None, job_root=None, pairing=None, name=None, boot_id=None, agent_instructions=None):
        self.tmux = tmux
        self.credentials = credentials
        self.native = native
        self.pairing = pairing
        self.name = name or socket.gethostname().split(".")[0]
        self.restarts = PaneRestarts(tmux, restart_db) if restart_db is not None else None
        may_launch = bool(projects) or (tmux.sockets and (pairing or any(device.shell for device in credentials.values())))
        if self.restarts is not None:
            with self.restarts.db:
                self.restarts.db.execute("""
                    CREATE TABLE IF NOT EXISTS host_appearance (
                        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                        title TEXT, color TEXT NOT NULL, icon TEXT NOT NULL
                    )
                """)
        self.new_sessions = NewSessions(tmux, projects or {}, self.restarts.db, boot_id, agent_instructions) if may_launch and self.restarts else None
        self.jobs = ProjectJobs(tmux, projects, job_profiles, self.restarts.db, job_root) if job_profiles else None
        self.native_input = asyncio.Lock()
        self.native_restarts = NativeRestarts(native, self.restarts.db, self.native_input) if native and self.restarts else None
        self.viewers: dict[SessionKey, set[Viewer]] = {}
        self.controllers: dict[SessionKey, Viewer] = {}
        self.control_revision = 0
        self.image_directory = None
        self.image_bytes = 0
        self.boot_time = psutil.boot_time()

    def may_edit_appearance(self, request, device):
        return self.restarts is not None and (device.manage_host or (
            device.control and device.paired_id is None and device.name == "This Mac"
            and request.remote == "127.0.0.1" and not request.secure
        ))

    def appearance(self):
        row = self.restarts.db.execute(
            "SELECT title, color, icon FROM host_appearance WHERE singleton = 1").fetchone()
        title, color, icon = row if row else (None, "cyan", "desktopcomputer")
        return {"title": title or self.name, "color": color, "icon": icon}

    async def agent_setup(self, request):
        device = self.authenticate(request)
        if self.new_sessions is None or not self.may_edit_appearance(request, device):
            raise web.HTTPForbidden(text="This device cannot set up agents on the host.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid agent setup request.")
        if not isinstance(body, dict) or not all(isinstance(body.get(key), str) for key in ("tool", "account", "action")):
            raise web.HTTPBadRequest(text="Invalid agent setup request.")
        result = await asyncio.to_thread(self.new_sessions.set_up_agent, body["tool"], body["account"], body["action"],
                                         self.tmux.executable)
        return web.json_response(result, headers={"Cache-Control": "no-store"})

    async def edit_appearance(self, request):
        device = self.authenticate(request)
        if not self.may_edit_appearance(request, device):
            raise web.HTTPForbidden(text="This device cannot change the shared host appearance.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid host appearance.")
        if not isinstance(body, dict):
            raise web.HTTPBadRequest(text="Invalid host appearance.")
        title, color, icon = (body.get(key) for key in ("title", "color", "icon"))
        if title is not None and (not isinstance(title, str) or not title.isprintable() or not 1 <= len(title.strip()) <= 80):
            raise web.HTTPBadRequest(text="Enter a printable host name of up to 80 characters.")
        if color not in ("cyan", "blue", "violet", "pink", "orange", "green", "slate") or icon not in (
                "desktopcomputer", "laptopcomputer", "server.rack", "macmini", "externaldrive", "terminal"):
            raise web.HTTPBadRequest(text="Choose a supported host color and icon.")
        with self.restarts.db:
            self.restarts.db.execute("""
                INSERT INTO host_appearance VALUES (1, ?, ?, ?)
                ON CONFLICT(singleton) DO UPDATE SET title=excluded.title, color=excluded.color, icon=excluded.icon
            """, (title.strip() if title is not None else None, color, icon))
        return web.json_response(self.appearance(), headers={"Cache-Control": "no-store"})

    def device_stats(self):
        memory = psutil.virtual_memory()
        stats = {
            "platform": "macOS" if sys.platform == "darwin" else "Linux",
            "uptime_seconds": max(0, int(time.time() - self.boot_time)),
            "load_one_minute": psutil.getloadavg()[0],
            "logical_cpus": psutil.cpu_count(),
            "memory_bytes": memory.total,
            "memory_available_bytes": memory.available,
        }
        try:
            disk = psutil.disk_usage(Path.home())
        except OSError:
            return stats
        return {**stats, "disk_bytes": disk.total, "disk_available_bytes": disk.free}

    def authenticate(self, request: web.Request) -> Device:
        # The native clients send Authorization headers. Disallow browser origins so
        # a web page cannot establish a terminal attachment by using this endpoint.
        if "Origin" in request.headers:
            raise web.HTTPForbidden()
        candidate = request.headers.get("Authorization", "")
        for token, identity in self.credentials.items():
            if hmac.compare_digest(candidate.encode(), f"Bearer {token}".encode()):
                return identity
        if self.pairing is not None and candidate.startswith("Bearer "):
            device = self.pairing.lookup(candidate[7:])
            if device is not None:
                identity, name, control, session_access = device
                return Device(DEVICE_PREFIX + identity, bool(control),
                              restart=bool(control and session_access == SessionAccess.RESTART),
                              shell=bool(control), paired_id=identity, paired_name=name,
                              close_sessions=bool(control and session_access >= SessionAccess.CLOSE))
        raise web.HTTPUnauthorized()

    async def redeem_invite(self, request):
        if "Origin" in request.headers:
            raise web.HTTPForbidden()
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid pairing request.")
        if not isinstance(body, dict):
            raise web.HTTPBadRequest(text="Invalid pairing request.")
        token = self.pairing.redeem(body.get("secret"))
        if token is None:
            raise web.HTTPUnauthorized(text="This pairing invite is invalid, expired or already used.")
        return web.json_response({"token": token}, headers={"Cache-Control": "no-store"})

    async def inventory(self, request: web.Request) -> web.Response:
        device = self.authenticate(request)
        observed_at = time.time_ns()
        previously_live = self.new_sessions.live_before_inventory() if self.new_sessions else {}
        sources = {socket: self.tmux.sessions(socket, read_activity=True) for socket in self.tmux.sockets}
        if self.native is not None:
            sources["iterm2"] = self.native_sessions()
        results = await asyncio.gather(*sources.values(), return_exceptions=True)
        sessions, errors, active = [], {}, {}
        for socket, result in zip(sources, results):
            if isinstance(result, BaseException):
                if not isinstance(result, web.HTTPException):
                    raise result
                errors[socket] = result.text
            else:
                active[socket] = {session.backend_name: (session.last_used_at, session.codex_conversation) for session in result}
                sessions.extend(session.payload() for session in result if self.can_view(device, session))
        if self.new_sessions:
            self.new_sessions.remember_inventory(previously_live, active, observed_at)
        projects = self.new_sessions.list_projects(device.session_destinations) if self.new_sessions else []
        recovery = self.new_sessions.recoverable(device.session_destinations, active) if self.new_sessions else []
        appearance = self.appearance() if self.restarts is not None else None
        agents = await asyncio.to_thread(self.new_sessions.agents, device) if self.new_sessions else []
        agent_instructions = await asyncio.to_thread(self.new_sessions.agent_instructions, device) if self.new_sessions else None
        return web.json_response({"sessions": sessions, "errors": errors, "may_control": device.control,
                                  "projects": projects, "recoverable": recovery, "online_sources": sorted(active),
                                  "login_tools": self.new_sessions.login_tools(device) if self.new_sessions else [],
                                  "folder_browser": self.new_sessions is not None and device.control and bool(projects),
                                  "recent_folders": self.new_sessions.recent_folders(device) if self.new_sessions else [],
                                  "agents": agents,
                                  "agent_instructions": agent_instructions,
                                  "may_setup_agents": self.new_sessions is not None and self.may_edit_appearance(request, device),
                                   "device_stats": self.device_stats(),
                                  "host_name": appearance["title"] if appearance is not None else self.name,
                                  "appearance": appearance,
                                  "may_edit_appearance": self.may_edit_appearance(request, device),
                                  "image_uploads": device.control, "session_rename": device.control,
                                  "session_close": device.restart or device.close_sessions},
                                 headers={"Cache-Control": "no-store"})

    def can_view(self, device, session):
        if session.backend_name.startswith(LOGIN_PREFIX):
            return self.new_sessions is not None and self.new_sessions.may_view_login(device, session.backend_name)
        if not session.backend_name.startswith(JOB_PREFIX):
            return True
        return self.jobs is not None and self.jobs.visible(device, session.backend_name)

    async def native_sessions(self):
        panes = await self.native.panes()
        metadata = await asyncio.gather(*(self.native.metadata(pane) for pane in panes))
        return [Session("iterm2", pane.session_id, pane.session_id, title, 1, 0, "iterm2", **agent_activity(report))
                for pane, (title, report) in zip(panes, metadata) if title is not None]

    async def new_session(self, request):
        device = self.authenticate(request)
        try:
            payload = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid new session request.")
        return web.json_response(await self.new_sessions.request(device, payload))

    async def matching_sessions(self, request):
        device = self.authenticate(request)
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot look up sessions by folder.")
        path = self.new_sessions.folder(device, request.query.get("project"), request.query.get("path"))
        socket = self.new_sessions.projects[request.query.get("project")].socket
        sessions = await self.tmux.sessions(socket)
        matches = []
        if sessions:
            fields = "#{session_id}\t#{pid}.#{start_time}.#{session_created}\tx#{q:pane_current_path}"
            status, data, _ = await self.tmux.run(socket, "list-sessions", "-F", fields)
            if status == 0:
                try:
                    values = shlex.split(data.decode("utf-8"))
                except ValueError as error:
                    raise web.HTTPServiceUnavailable(text="Could not read the session folders.") from error
                if len(values) % 3:
                    raise web.HTTPServiceUnavailable(text="Could not read the session folders.")
                keys = {(identity, generation) for identity, generation, directory in zip(values[::3], values[1::3], values[2::3])
                        if directory == "x" + str(path)}
                matches = [{"session": session.payload(), "created_at": int(session.generation.rsplit(".", 1)[1])}
                           for session in sessions if (session.id, session.generation) in keys
                           and session.kind == "tmux" and not session.job_id and self.can_view(device, session)]
        matches.sort(key=lambda item: item["created_at"], reverse=True)
        return web.json_response(matches[:5], headers={"Cache-Control": "no-store"})

    async def session_directories(self, request):
        device = self.authenticate(request)
        folders = await self.new_sessions.folders(device, request.query.get("project"), request.query.get("path"))
        return web.json_response(folders, headers={"Cache-Control": "no-store"})

    async def session_history(self, request):
        device = self.authenticate(request)
        socket, identity, generation = (request.query.get(key, "") for key in ("socket", "id", "generation"))
        limit = 800
        if socket == "iterm2" and self.native is not None:
            lines = await self.native.history(identity, generation, limit)
        else:
            session = await self.tmux.resolve(socket, identity, generation)
            if not self.can_view(device, session):
                raise web.HTTPForbidden(text="This session belongs to another device.")
            status, data, _ = await self.tmux.run(socket, "capture-pane", "-p", "-J", "-S", f"-{limit}", "-t", session.id)
            if status:
                raise web.HTTPConflict(text="tmux could not read the active pane's history.")
            lines = data.decode("utf-8", errors="replace").split("\n")[-limit:]
        # User terminals may contain long unwrapped lines or images. Bound the
        # response and retain the most recent text. Nothing is written to disk.
        kept, size = [], 0
        for line in reversed(lines):
            encoded = line.encode("utf-8")
            remaining = 400 * 1024 - size
            if len(encoded) > remaining:
                if remaining:
                    kept.append(encoded[-remaining:].decode("utf-8", errors="ignore"))
                break
            size += len(encoded)
            kept.append(line)
        return web.json_response({"lines": list(reversed(kept))}, headers={"Cache-Control": "no-store"})

    async def session_conversation(self, request):
        device = self.authenticate(request)
        query = request.query
        socket, identity, generation = (query.get(key, "") for key in ("socket", "id", "generation"))
        offsets = {}
        for key in ("before", "after", "limit"):
            if key in query:
                if not (query[key].isascii() and query[key].isdecimal() and len(query[key]) <= 15):
                    raise web.HTTPBadRequest(text="Invalid conversation request.")
                offsets[key] = int(query[key])
        if "before" in offsets and "after" in offsets:
            raise web.HTTPBadRequest(text="Invalid conversation request.")
        if socket == "iterm2":
            raise web.HTTPNotFound(text="No conversation found for this session.")
        session = await self.tmux.resolve(socket, identity, generation, read_activity=True)
        if not self.can_view(device, session):
            raise web.HTTPForbidden(text="This session belongs to another device.")
        if session.kind != "tmux" or session.agent_name not in conversations.AGENTS:
            raise web.HTTPNotFound(text="No conversation found for this session.")
        status, data, _ = await self.tmux.run(
            socket, "display-message", "-p", "-t", session.id, "#{pane_pid}\t#{pane_tty}\t#{@gitkittie_agent_state}\t#{pane_current_path}")
        fields = data.decode("utf-8", errors="replace").rstrip("\n").split("\t", 3) if status == 0 else []
        if len(fields) != 4:
            raise web.HTTPNotFound(text="No conversation found for this session.")
        path = await asyncio.to_thread(self.conversation_file, session, *fields)
        if path is None:
            raise web.HTTPNotFound(text="No conversation found for this session.")
        try:
            page = await asyncio.to_thread(
                conversations.read_page, path, session.agent_name, before=offsets.get("before"),
                after=offsets.get("after"), limit=offsets.get("limit", conversations.DEFAULT_LIMIT))
        except conversations.BadOffset as error:
            raise web.HTTPBadRequest(text=str(error))
        except OSError:
            raise web.HTTPNotFound(text="No conversation found for this session.")
        return web.json_response(page, headers={"Cache-Control": "no-store"})

    def conversation_file(self, session, pane_pid, terminal, report, folder):
        home = Path.home()
        if session.agent_name == "claude":
            started = conversations.claude_started(int(pane_pid), terminal) if pane_pid.isdecimal() else None
            return conversations.locate_claude(home, report, folder, started)
        thread = session.codex_conversation[0] if session.codex_conversation else None
        if thread is None and report.startswith("{"):
            try:
                body = json.loads(report)
            except (ValueError, RecursionError):
                body = None
            if isinstance(body, dict) and body.get("agent") == "codex" and isinstance(body.get("session"), str):
                thread = body["session"]
        located = conversations.locate_codex(home, thread)
        if located is None and pane_pid.isdecimal():
            launch = conversations.codex_launch(int(pane_pid), terminal)
            if launch is not None:
                located = conversations.locate_codex_by_start(home, *launch)
        return located

    async def list_panes(self, request):
        self.authorize_restart(request)
        if request.query.get("socket") == "iterm2" and self.native_restarts is not None:
            return web.json_response(await self.native_restarts.preview(request.query.get("id", ""),
                                                                        request.query.get("generation", "")))
        target = await self.tmux.resolve(*(request.query.get(k, "") for k in ("socket", "id", "generation")))
        if target.kind == "login" or target.backend_name.startswith(JOB_PREFIX):
            raise web.HTTPForbidden(text="This session has its own lifecycle.")
        return web.json_response(await self.restarts.list_panes(target))

    async def restart_pane(self, request):
        name = self.authorize_restart(request)
        try:
            data = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid restart request.")
        if isinstance(data, dict) and data.get("socket") == "iterm2" and self.native_restarts is not None:
            return web.json_response(await self.native_restarts.request(name, data))
        return web.json_response(await self.restarts.request(name, data))

    async def restart_status(self, request):
        name = self.authorize_restart(request)
        key = self.restarts.identity(request.match_info["id"])
        result = await self.native_restarts.status(name, key) if self.native_restarts else None
        if result is None:
            result = await self.restarts.status(name, key)
        return web.json_response(result, headers={"Cache-Control": "no-store"})

    def authorize_restart(self, request):
        device = self.authenticate(request)
        if not device.restart:
            raise web.HTTPForbidden(text="This device does not have permission to restart panes.")
        return device.name

    async def rename_session(self, request):
        device = self.authenticate(request)
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot rename sessions.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Enter a session name.")
        label = body.get("name") if isinstance(body, dict) else None
        if not isinstance(label, str) or not label.isprintable() or not 1 <= len(label.strip()) <= 80:
            raise web.HTTPBadRequest(text="Enter a printable session name of up to 80 characters.")
        label = label.strip()
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        if key[0] == "iterm2" and self.native is not None:
            pane = await self.native.resolve(key[1], key[2])
            name, _ = await self.native.metadata(pane)
            if name is None:
                raise web.HTTPConflict(text="Rename this pane from its tmux session.")
            await self.native.rename(pane, label)
            target = next((item for item in await self.native_sessions() if item.id == pane.session_id), None)
        else:
            current = await self.tmux.resolve(*key)
            if current.kind == "login" or not self.can_view(device, current):
                raise web.HTTPForbidden(text="This session cannot be renamed.")
            code, _, _ = await self.tmux.run(current.socket, "set-option", "-t", current.id, "@gitkittie_label",
                                             tmux_arguments.literal(label))
            if code:
                raise web.HTTPConflict(text="The host could not rename the session.")
            if self.new_sessions is not None:
                self.new_sessions.remember_name(current.backend_name, label)
            target = await self.tmux.resolve(*key)
        if target is None:
            raise web.HTTPConflict(text="The renamed session is no longer available.")
        return web.json_response(target.payload(), headers={"Cache-Control": "no-store"})

    async def close_session(self, request):
        device = self.authenticate(request)
        if not (device.restart or device.close_sessions):
            raise web.HTTPForbidden(text="This device cannot close sessions.")
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        if key[0] == "iterm2" and self.native is not None:
            await self.native.close_pane(*key[1:])
        else:
            observed_at = time.time_ns()
            session = await self.tmux.resolve(*key, read_activity=True)
            if session.kind == "login" or session.job_id is not None or not self.can_view(device, session):
                raise web.HTTPForbidden(text="This session cannot be closed from the sidebar.")
            # Check the generation again inside tmux before killing the session.
            matches = f"#{{==:#{{pid}}.#{{start_time}}.#{{session_created}},{session.generation}}}"
            code, output, _ = await self.tmux.run(session.socket, "if-shell", "-F", "-t", session.id, matches,
                                                 f"kill-session -t '{session.id}'", "display-message -p stale")
            if code or output.strip():
                raise web.HTTPConflict(text="This session changed or could not be closed. Refresh the session list.")
            if self.new_sessions:
                self.new_sessions.remember_closed(session, observed_at)
        return web.json_response({"closed": True}, headers={"Cache-Control": "no-store"})

    async def codex_resume(self, request):
        device = self.authenticate(request)
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        controller = self.controllers.get(key)
        if controller is None or controller.device_name != device.name:
            raise web.HTTPForbidden(text="Take input control before copying a resume command.")
        target = await self.tmux.resolve(*key)
        if target.kind != "tmux" or not self.can_view(device, target):
            raise web.HTTPForbidden(text="Resume is unavailable for this session.")
        status, output, _ = await self.tmux.run(target.socket, "display-message", "-p", "-t", target.id,
                                                "#{pane_current_command}\t#{pane_tty}\t#{@gitkittie_agent_state}")
        if self.controllers.get(key) is not controller or controller.socket.closed:
            raise web.HTTPConflict(text="Input control changed before the conversation could be verified.")
        fields = output.decode("utf-8", errors="replace").rstrip("\n").split("\t", 2)
        if status != 0 or len(fields) != 3 or AGENT_COMMANDS.get(fields[0]) != "codex":
            raise web.HTTPConflict(text="No recent Codex conversation ID was reported for the active pane.")
        _, terminal, report = fields
        if not report.startswith("{") or len(report) > 8192 or agent_roster(report, "codex", terminal) is None:
            raise web.HTTPConflict(text="No recent Codex conversation ID was reported for the active pane.")
        identity = json.loads(report).get("session")
        if not isinstance(identity, str) or not re.fullmatch(
                r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", identity):
            raise web.HTTPConflict(text="The reported Codex conversation ID cannot be resumed with this command.")
        return web.json_response({"id": identity}, headers={"Cache-Control": "no-store"})

    async def upload_image(self, request):
        device = self.authenticate(request)
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        controller = self.controllers.get(key)
        if controller is None or controller.device_name != device.name:
            raise web.HTTPForbidden(text="Take input control before adding an image.")
        if key[0] != "iterm2":
            target = await self.tmux.resolve(*key)
            if target.kind == "login" or not self.can_view(device, target):
                raise web.HTTPForbidden(text="This session does not accept images.")
        try:
            data = await request.clone(client_max_size=MAX_IMAGE + 1).read()
        except web.HTTPRequestEntityTooLarge:
            raise web.HTTPRequestEntityTooLarge(max_size=MAX_IMAGE, actual_size=MAX_IMAGE + 1,
                                                text="Choose an image smaller than 8 MB.")
        if len(data) > MAX_IMAGE:
            raise web.HTTPRequestEntityTooLarge(max_size=MAX_IMAGE, actual_size=len(data),
                                                text="Choose an image smaller than 8 MB.")
        if data.startswith(b"\x89PNG\r\n\x1a\n"):
            extension = ".png"
        elif data.startswith(b"\xff\xd8\xff"):
            extension = ".jpg"
        else:
            raise web.HTTPUnsupportedMediaType(text="Choose a PNG or JPEG image.")
        if self.controllers.get(key) is not controller or controller.socket.closed:
            raise web.HTTPConflict(text="Input control changed while the image was uploading.")
        if self.image_bytes + len(data) > MAX_IMAGE_CACHE:
            raise web.HTTPInsufficientStorage(text="The host’s temporary image storage is full.")
        if self.image_directory is None:
            self.image_directory = tempfile.TemporaryDirectory(prefix="gitkittie-images.")
        directory = Path(self.image_directory.name)
        with tempfile.NamedTemporaryFile(mode="wb", prefix="image-", suffix=extension,
                                         dir=directory, delete=False) as image:
            image.write(data)
        self.image_bytes += len(data)
        return web.json_response({"path": image.name}, headers={"Cache-Control": "no-store"})

    async def attach(self, request: web.Request) -> web.WebSocketResponse:
        device = self.authenticate(request)
        socket, identity, generation = (request.query.get(k, "") for k in ("socket", "id", "generation"))
        if socket == "iterm2" and self.native is not None:
            pane = await self.native.resolve(identity, generation)
            key = (socket, identity, generation)
            ws = web.WebSocketResponse(heartbeat=20, max_msg_size=16 * 1024)
            decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")

            async def type_native(data, controls):
                text = decoder.decode(data)
                if text and controls():
                    await self.native.type(pane, text)

            async def frames():
                async with aclosing(self.native.frames(pane)) as captures:
                    async for image in captures:
                        await ws.send_bytes(image)

            supports_restart = self.native_restarts is not None
            viewer = Viewer(device.paired_name or device.name, ws, device.control, device.restart and supports_restart,
                            device.paired_id, device.name, supports_restart)
            return await self.serve_attachment(request, key, viewer,
                                               frames, type_native, native=True, reset_input=decoder.reset)

        target = await self.tmux.resolve(socket, identity, generation)
        if not self.can_view(device, target):
            raise web.HTTPForbidden(text="This session belongs to another device.")
        is_job = target.backend_name.startswith(JOB_PREFIX)
        try:
            columns = int(request.query.get("columns", "80"))
            rows = int(request.query.get("rows", "24"))
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid terminal dimensions")
        if not 2 <= columns <= 500 or not 2 <= rows <= 300:
            raise web.HTTPBadRequest(text="Invalid terminal dimensions")
        key = (target.socket, target.id, target.generation)
        ws = web.WebSocketResponse(heartbeat=20, max_msg_size=16 * 1024)
        master, slave = pty.openpty()
        try:
            # Each viewer has a separate tmux client and PTY. tmux honors this
            # flag while an ordinary client is attached. With only flagged
            # clients it falls back to its own window-size policy.
            os.set_blocking(master, False)
            set_size(master, columns, rows)
            env = {key: value for key, value in os.environ.items()
                   if key not in {"TMUX", "TMUX_PANE", "ITERM2_COOKIE", "ITERM2_KEY"}}
            env["TERM"] = "xterm-256color"
            env["COLORTERM"] = "truecolor"
            process = await asyncio.create_subprocess_exec(
                *self.tmux.command(target.socket, "-T", "hyperlinks", "attach-session",
                                   "-f", "ignore-size", "-t", target.id),
                stdin=slave, stdout=slave, stderr=slave, env=env, start_new_session=True,
            )
        except BaseException:
            os.close(master)
            raise
        finally:
            os.close(slave)

        def resize(columns, rows):
            set_size(master, columns, rows)
            # tmux inherits PTY handles without a controlling terminal.
            process.send_signal(signal.SIGWINCH)

        try:
            await self.tmux.resolve(target.socket, target.id, target.generation)
            supports_restart = self.restarts is not None and not is_job and target.kind != "login"
            viewer = Viewer(device.paired_name or device.name, ws, device.control and not is_job,
                            device.restart and supports_restart, device.paired_id, device.name, supports_restart)
            return await self.serve_attachment(request, key, viewer,
                                               lambda: stream_output(master, ws),
                                               lambda data, controls: write_input(master, data, controls), resize)
        finally:
            os.close(master)
            if process.returncode is None:
                try:
                    process.terminate()
                except ProcessLookupError:
                    pass
            await process.wait()

    async def serve_attachment(self, request, key, viewer, stream, write, resize=None, *, native=False, reset_input=None):
        ws = viewer.socket

        def controls():
            return self.controllers.get(key) is viewer

        async def send_output():
            try:
                await stream()
            except ConnectionError:
                pass
            await ws.close()

        await ws.prepare(request)
        self.viewers.setdefault(key, set()).add(viewer)
        output_task = asyncio.create_task(send_output())
        try:
            await self.broadcast_controller(key)
            async for message in ws:
                if message.type == WSMsgType.BINARY and controls():
                    if self.restarts is not None and key in self.restarts.active_sessions:
                        continue
                    if native:
                        async with self.native_input:
                            restarting = self.native_restarts and key[1] in self.native_restarts.active
                            if controls() and not restarting:
                                await write(message.data, controls)
                    else:
                        await write(message.data, controls)
                elif message.type == WSMsgType.TEXT:
                    try:
                        action = json.loads(message.data)
                    except ValueError:
                        continue
                    if not isinstance(action, dict):
                        continue
                    kind = action.get("type")
                    if kind in ("take_control", "take_control_if_free") and viewer.may_control:
                        if reset_input:
                            reset_input()
                        if native:
                            async with self.native_input:
                                if kind == "take_control" or key not in self.controllers:
                                    self.set_controller(key, viewer)
                        elif kind == "take_control" or key not in self.controllers:
                            self.set_controller(key, viewer)
                        await self.broadcast_controller(key)
                    elif kind == "release_control" and controls():
                        self.set_controller(key, None)
                        await self.broadcast_controller(key)
                    elif kind == "resize" and resize:
                        columns, rows = action.get("columns"), action.get("rows")
                        if type(columns) is int and type(rows) is int and 2 <= columns <= 500 and 2 <= rows <= 300:
                            resize(columns, rows)
        except (ConnectionError, ProcessLookupError, TimeoutError):
            await ws.close()
        finally:
            output_task.cancel()
            selected = self.viewers[key]
            selected.discard(viewer)
            if not selected:
                self.viewers.pop(key)
            if controls():
                self.set_controller(key, None)
                await self.broadcast_controller(key)
            await asyncio.gather(output_task, return_exceptions=True)
        return ws

    def set_controller(self, key, viewer):
        if viewer is None:
            self.controllers.pop(key, None)
        else:
            self.controllers[key] = viewer
        self.control_revision += 1

    async def broadcast_controller(self, key: "SessionKey"):
        controller = self.controllers.get(key)
        revision = self.control_revision
        for viewer in list(self.viewers.get(key, ())):
            try:
                await asyncio.wait_for(viewer.socket.send_json({
                    "type": "controller",
                    "revision": revision,
                    "name": controller.name if controller else None,
                    "you_control": viewer is controller,
                    "may_control": viewer.may_control,
                    "may_restart": viewer.may_restart,
                }), timeout=2)
            except (ConnectionError, TimeoutError):
                await viewer.socket.close()


SessionKey = tuple[str, str, str]


@dataclass(eq=False)
class Viewer:
    name: str
    socket: web.WebSocketResponse
    may_control: bool
    may_restart: bool = False
    paired_id: str | None = None
    device_name: str | None = None
    supports_restart: bool = False


def set_size(master: int, columns: int, rows: int):
    fcntl.ioctl(master, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))


async def write_input(master: int, data: bytes, controls):
    # Never queue keyboard data across a lease transition.
    loop = asyncio.get_running_loop()
    while data and controls():
        try:
            count = os.write(master, data)
        except BlockingIOError:
            writable = loop.create_future()
            loop.add_writer(master, lambda: not writable.done() and writable.set_result(None))
            try:
                await asyncio.wait_for(writable, timeout=2)
            finally:
                loop.remove_writer(master)
            continue
        if count == 0:
            return
        data = data[count:]


async def stream_output(master: int, ws: web.WebSocketResponse):
    loop = asyncio.get_running_loop()
    try:
        while not ws.closed:
            ready = loop.create_future()

            def can_read():
                if not ready.done():
                    ready.set_result(None)

            loop.add_reader(master, can_read)
            try:
                await ready
            finally:
                loop.remove_reader(master)
            try:
                data = os.read(master, 65536)
            except BlockingIOError:
                continue
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not data:
                break
            await ws.send_bytes(data)
    except ConnectionError:
        pass


def load_credentials(path: Path) -> dict[str, Device]:
    with path.open() as file:
        mode = os.fstat(file.fileno())
        if not stat.S_ISREG(mode.st_mode) or mode.st_mode & 0o077 or mode.st_uid != os.getuid():
            raise ValueError("The credential file must be owned by this user and private (0600).")
        entries = json.load(file)
    if not isinstance(entries, dict) or not entries:
        raise ValueError("Add at least one device credential.")
    credentials = {}
    for name, entry in entries.items():
        if (not isinstance(name, str) or not name.strip() or name.startswith(DEVICE_PREFIX) or not isinstance(entry, dict)
                or not isinstance(entry.get("token"), str) or not TOKEN.fullmatch(entry["token"])
                or type(entry.get("control")) is not bool or type(entry.get("restart", False)) is not bool
                or type(entry.get("shell", False)) is not bool
                or type(entry.get("manage_host", False)) is not bool
                or entry["token"] in credentials):
            raise ValueError("Each device needs a unique token and Boolean permissions.")
        projects = entry.get("projects", [])
        if not isinstance(projects, list) or not all(isinstance(project, str) and PROJECT_ID.fullmatch(project)
                                                      for project in projects):
            raise ValueError("The projects permission must be a list of project IDs.")
        job_grants = []
        for key in ("jobs", "observe_jobs"):
            grants = entry.get(key, [])
            if not isinstance(grants, list) or not all(
                    isinstance(grant, str) and len(grant.split("/")) == 2 and
                    all(PROJECT_ID.fullmatch(part) for part in grant.split("/")) for grant in grants):
                raise ValueError("Job grants must be in project/profile form.")
            job_grants.append(frozenset(grants))
        credentials[entry["token"]] = Device(name, entry["control"], entry.get("restart", False),
                                           frozenset(projects), *job_grants, shell=entry.get("shell", False),
                                           manage_host=entry.get("manage_host", False))
    return credentials


def create_app(host: Host, *, pairing_requests=False, pairing_pin=None) -> web.Application:
    app = web.Application(client_max_size=16 * 1024)
    app.router.add_get("/v1/sessions", host.inventory, allow_head=False)
    app.router.add_get("/v1/attach", host.attach, allow_head=False)
    app.router.add_get("/v1/history", host.session_history, allow_head=False)
    app.router.add_get("/v1/session-conversation", host.session_conversation, allow_head=False)
    app.router.add_post("/v1/session-image", host.upload_image)
    app.router.add_post("/v1/session-name", host.rename_session)
    app.router.add_post("/v1/session-close", host.close_session)
    app.router.add_post("/v1/host-appearance", host.edit_appearance)
    app.router.add_post("/v1/agent-setup", host.agent_setup)
    app.router.add_get("/v1/session-codex-resume", host.codex_resume, allow_head=False)
    if host.pairing is not None:
        app.router.add_post("/v1/pair", host.redeem_invite)
        if pairing_requests:
            mount_pairing_requests(app, host)
            if pairing_pin:
                mount_pairing_approval(app, host, pairing_pin)

        async def refresh_paired_access():
            while True:
                await asyncio.sleep(1)
                active = host.pairing.active_devices()
                revoked = []
                changed = set()
                for key, viewers in host.viewers.items():
                    for viewer in viewers:
                        if viewer.paired_id is None:
                            continue
                        access = active.get(viewer.paired_id)
                        if access is None:
                            revoked.append(viewer.socket)
                            continue
                        may_restart = viewer.supports_restart and access == SessionAccess.RESTART
                        if viewer.may_restart != may_restart:
                            viewer.may_restart = may_restart
                            changed.add(key)
                await asyncio.gather(*(socket.close(code=1008) for socket in revoked))
                if changed:
                    host.control_revision += 1
                    for key in changed:
                        await host.broadcast_controller(key)

        async def monitor_pairings(_app):
            task = asyncio.create_task(refresh_paired_access())
            try:
                yield
            finally:
                task.cancel()
                await asyncio.gather(task, return_exceptions=True)
                host.pairing.close()

        app.cleanup_ctx.append(monitor_pairings)
    if host.new_sessions is not None:
        app.router.add_post("/v1/sessions", host.new_session)
        app.router.add_get("/v1/session-directories", host.session_directories, allow_head=False)
        app.router.add_get("/v1/session-matches", host.matching_sessions, allow_head=False)

        async def reconcile_sessions(_app):
            await host.new_sessions.reconcile_replacements()

        app.on_startup.append(reconcile_sessions)
    if host.jobs is not None:
        mount_jobs(app, host)
    if host.restarts is not None:
        app.router.add_get("/v1/panes", host.list_panes, allow_head=False)
        app.router.add_post("/v1/panes/restart", host.restart_pane)
        app.router.add_get("/v1/panes/restart/{id}", host.restart_status, allow_head=False)

        async def close_restarts(_app):
            if host.new_sessions is not None:
                await host.new_sessions.close()
            if host.native_restarts is not None:
                await host.native_restarts.close()
            if host.jobs is not None:
                await host.jobs.close()
            await host.restarts.close()

        app.on_cleanup.append(close_restarts)

    async def close_attachments(_app):
        sockets = [viewer.socket for viewers in host.viewers.values() for viewer in viewers]
        await asyncio.gather(*(socket.close(code=1001) for socket in sockets), return_exceptions=True)

    app.on_shutdown.append(close_attachments)

    async def clean_images(_app):
        if host.image_directory is not None:
            host.image_directory.cleanup()
            host.image_directory = None

    app.on_cleanup.append(clean_images)
    if host.native is not None:
        async def close_native(_app):
            await host.native.close()
        app.on_cleanup.append(close_native)
    return app


def authorize_pairing_admin(host, request):
    device = host.authenticate(request)
    if request.secure or request.remote != "127.0.0.1" or device.name != "This Mac" or device.paired_id:
        raise web.HTTPForbidden()


@dataclass
class PairApproval:
    receipt: str
    device: str
    verifier: bytes
    expires: float
    status: str = "pending"


def mount_pairing_approval(app, host, pin):
    requests = {}
    route = "/v1/pair-approval"

    def reply(value):
        return web.json_response(value, headers={"Cache-Control": "no-store"})

    def require_tls(request):
        if not request.secure or "Origin" in request.headers:
            raise web.HTTPForbidden()

    def find(request):
        receipt = request.match_info["receipt"]
        item = requests.get(receipt) if SECRET.fullmatch(receipt) else None
        if item is None or item.expires <= time.monotonic():
            raise web.HTTPGone(text="Pairing request expired. Send a new request.")
        return item

    async def submit(request):
        require_tls(request)
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid pairing request.")
        if not isinstance(body, dict) or body.get("device") not in ("iPhone", "iPad", "Mac"):
            raise web.HTTPBadRequest(text="Invalid pairing device.")
        verifier = body.get("verifier")
        if not isinstance(verifier, str) or not re.fullmatch(r"[0-9a-f]{64}", verifier):
            raise web.HTTPBadRequest(text="Invalid pairing verifier.")
        now = time.monotonic()
        for receipt, item in tuple(requests.items()):
            if item.expires <= now:
                del requests[receipt]
        if len(requests) >= 8 or any(item.status == "pending" for item in requests.values()):
            raise web.HTTPTooManyRequests(text="A pairing request is already waiting. Try again shortly.")
        receipt = secrets.token_urlsafe(32)
        requests[receipt] = PairApproval(receipt, body["device"], bytes.fromhex(verifier), now + 90)
        return reply({"receipt": receipt})

    async def status(request):
        require_tls(request)
        return reply({"status": find(request).status})

    async def cancel(request):
        require_tls(request)
        item = find(request)
        if item.status == "pending":
            item.status = "cancelled"
        return reply({"status": item.status})

    async def inbox(request):
        authorize_pairing_admin(host, request)
        item = next((item for item in requests.values()
                     if item.status == "pending" and item.expires > time.monotonic()), None)
        if item is None:
            return reply({"approval": None})
        check = hashlib.sha256(f"{pin}:{item.verifier.hex()}".encode("ascii")).hexdigest()[:12].upper()
        return reply({"approval": {"receipt": item.receipt, "device": item.device, "verification": check}})

    async def decide(request):
        authorize_pairing_admin(host, request)
        item = find(request)
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid pairing decision.")
        if not isinstance(body, dict) or type(body.get("accept")) is not bool:
            raise web.HTTPBadRequest(text="Invalid pairing decision.")
        if item.status != "pending":
            raise web.HTTPConflict(text="This pairing request is no longer waiting.")
        if body["accept"]:
            if not host.pairing.approve(item.verifier, item.device):
                raise web.HTTPConflict(text="This device is already paired.")
            item.status = "approved"
        else:
            item.status = "declined"
        return reply({"status": item.status})

    app.router.add_post(route, submit)
    app.router.add_get(route, inbox, allow_head=False)
    app.router.add_get(route + "/{receipt}", status, allow_head=False)
    app.router.add_post(route + "/{receipt}", decide)
    app.router.add_delete(route + "/{receipt}", cancel)


def mount_pairing_requests(app, host):
    pending = None
    next_request = 0

    async def request_pairing(request):
        nonlocal pending, next_request
        if not request.secure or "Origin" in request.headers:
            raise web.HTTPForbidden()
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid pairing request.")
        device = body.get("device") if isinstance(body, dict) else None
        if device not in ("iPhone", "iPad", "Mac"):
            raise web.HTTPBadRequest(text="Invalid pairing device.")
        now = time.monotonic()
        if now >= next_request and (pending is None or now >= pending[1]):
            pending = (device, now + 60)
            next_request = now + 12
        return web.json_response({"sent": True})

    async def read_request(request):
        nonlocal pending
        authorize_pairing_admin(host, request)
        name = pending[0] if pending is not None and time.monotonic() < pending[1] else None
        pending = None
        return web.json_response({"device": name})

    app.router.add_post("/v1/pair-request", request_pairing)
    app.router.add_get("/v1/pair-request", read_request, allow_head=False)


def mount_jobs(app, host):
    async def recover(_app):
        await host.jobs.recover(host.credentials.values())

    async def profiles(request):
        return web.json_response(host.jobs.available(host.authenticate(request)))

    async def submit(request):
        device = host.authenticate(request)
        try:
            data = await request.clone(client_max_size=(MAX_PATCH * 4 // 3) + MAX_TASK * 6 + 8192).json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid job request.")
        return web.json_response(await host.jobs.submit(device, data), status=202)

    async def inspect_job(request):
        return web.json_response(await host.jobs.inspect(host.authenticate(request), request.match_info["id"]),
                                 headers={"Cache-Control": "no-store"})

    async def cancel(request):
        return web.json_response(await host.jobs.cancel(host.authenticate(request), request.match_info["id"]))

    async def artifact(request):
        patch = host.jobs.artifact(host.authenticate(request), request.match_info["id"])
        return web.Response(body=patch, content_type="application/octet-stream",
                            headers={"Cache-Control": "no-store", "Content-Disposition": 'attachment; filename="changes.patch"'})

    app.router.add_get("/v1/job-profiles", profiles, allow_head=False)
    app.router.add_post("/v1/jobs", submit)
    app.router.add_get("/v1/jobs/{id}", inspect_job, allow_head=False)
    app.router.add_post("/v1/jobs/{id}/cancel", cancel)
    app.router.add_get("/v1/jobs/{id}/artifact", artifact, allow_head=False)
    app.on_startup.append(recover)


async def serve_local_and_network(app, local_port, address, port, tls, relay_port=None):
    runner = web.AppRunner(app, access_log=None)
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(signum, stop.set)
    try:
        await runner.setup()
        await web.TCPSite(runner, "127.0.0.1", local_port).start()
        await web.TCPSite(runner, address, port, ssl_context=tls).start()
        if relay_port is not None:
            await web.TCPSite(runner, "127.0.0.1", relay_port).start()
        await stop.wait()
    finally:
        await runner.cleanup()
        for signum in (signal.SIGINT, signal.SIGTERM):
            loop.remove_signal_handler(signum)


def main(argv=None, *, boot_id=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--credentials", type=Path)
    parser.add_argument("--name", type=host_name, help="Display name reported to paired clients")
    parser.add_argument("--pairing-store", type=Path, help="Private database for one-time device pairing")
    parser.add_argument("--port", type=int, default=47822)
    parser.add_argument("--local-port", type=int, help="Also listen for the local Mac on loopback")
    parser.add_argument("--relay-port", type=int, help="Listen for a private HTTPS proxy on loopback")
    parser.add_argument("--bind-address", type=ipaddress.ip_address, default="127.0.0.1")
    parser.add_argument("--tls-certificate", type=Path)
    parser.add_argument("--tls-key", type=Path)
    parser.add_argument("--tmux", default="tmux")
    parser.add_argument("--tmux-config", type=Path, help="Configuration for starting a new tmux server")
    parser.add_argument("--socket", type=Path, action="append", default=[])
    parser.add_argument("--no-default", action="store_true")
    parser.add_argument("--projects", type=Path, help="JSON file of project directories for New Session")
    parser.add_argument("--job-profiles", type=Path, help="JSON file of approved project commands")
    parser.add_argument("--agent-instructions", type=Path, help="Global agent instructions folder (default ~/Projects/Agents)")
    parser.add_argument("--iterm2", action="store_true", help="Allow access to ordinary iTerm2 panes (macOS)")
    parser.add_argument("--advertise-name", help="Bonjour name shown to nearby clients")
    parser.add_argument("--advertise-url", help="HTTPS endpoint announced to nearby clients")
    parser.add_argument("--advertise-interface", help="IPv4 address of the local interface to announce on")
    args = parser.parse_args(argv)
    ssl_context = None
    if args.tls_certificate or args.tls_key:
        if not args.tls_certificate or not args.tls_key:
            parser.error("Provide both --tls-certificate and --tls-key.")
        try:
            with args.tls_key.open("rb") as key:
                mode = os.fstat(key.fileno())
                if not stat.S_ISREG(mode.st_mode) or mode.st_uid != os.getuid() or mode.st_mode & 0o077:
                    raise ValueError("The TLS private key must be owned by this user and private (0600).")
            ssl_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ssl_context.load_cert_chain(args.tls_certificate, args.tls_key)
        except (OSError, ValueError) as error:
            parser.error(str(error))
    if not args.bind_address.is_loopback and ssl_context is None:
        parser.error("Listening on a network interface requires TLS.")
    if args.local_port is not None and ssl_context is None:
        parser.error("--local-port requires TLS for the network listener.")
    if args.relay_port is not None and args.local_port is None:
        parser.error("--relay-port requires the network listener.")
    sockets = {} if args.no_default else {"default": None}
    for index, socket in enumerate(args.socket, start=1):
        if not socket.is_absolute():
            parser.error("--socket requires an absolute path")
        sockets[f"socket-{index}"] = str(socket)
    if args.agent_instructions is not None and not args.agent_instructions.is_absolute():
        parser.error("--agent-instructions requires an absolute path")
    if not sockets and not args.iterm2:
        parser.error("Provide at least one tmux socket")
    configuration = args.credentials or args.pairing_store
    if configuration is None:
        parser.error("Provide --credentials, --pairing-store, or both.")
    restart_db = configuration.with_suffix(".restarts.sqlite3")
    job_root = configuration.with_suffix(".jobs")
    try:
        credentials = load_credentials(args.credentials) if args.credentials else {}
        projects = load_projects(args.projects, sockets) if args.projects else {}
        job_profiles = load_job_profiles(args.job_profiles, projects) if args.job_profiles else {}
        if any(profile.isolation == "offline" for profile in job_profiles.values()):
            protected = [file.resolve() for file in (args.credentials, args.pairing_store, restart_db, args.tls_key) if file]
            if any(job_sandbox.in_readable_runtime(file) for file in protected):
                raise ValueError("Offline jobs require credentials outside sandbox-readable tool directories.")
            private_files = {*protected, *(file.with_name(file.name + suffix) for file in protected
                                            for suffix in ("-wal", "-shm", "-journal"))}
            if any(Path(file) in private_files for profile in job_profiles.values() for file in profile.read_only_files):
                raise ValueError("Offline profiles cannot grant access to credentials or the host database.")
    except (ValueError, OSError) as error:
        parser.error(str(error))
    native = None
    if args.iterm2:
        if not sys.platform == "darwin":
            parser.error("--iterm2 requires macOS")
        try:
            from native_iterm import NativeITerm
        except ModuleNotFoundError as error:
            parser.error(f"Install host/requirements-iterm2.txt first (missing {error.name}).")
        native = NativeITerm()
    advertisement = None
    pairing_pin = certificate_pin(args.tls_certificate) if args.tls_certificate else None
    announce = (args.advertise_name, args.advertise_url, args.advertise_interface)
    if any(value is not None for value in announce):
        if not all(announce):
            parser.error("Use --advertise-name, --advertise-url and --advertise-interface together.")
        from terminal_discovery import TerminalAdvertisement
        try:
            address = urlsplit(args.advertise_url)
            direct_pairing = (args.pairing_store and args.local_port is not None and address.path in ("", "/")
                              and address.hostname == str(args.bind_address) and (address.port or 443) == args.port)
            advertisement = TerminalAdvertisement(*announce, pairing_fingerprint=pairing_pin if direct_pairing else None)
        except ValueError as error:
            parser.error(str(error))
    try:
        pairing = PairingStore(args.pairing_store) if args.pairing_store else None
    except (OSError, ValueError) as error:
        parser.error(str(error))
    app = create_app(Host(Tmux(args.tmux, sockets, args.tmux_config), credentials, native, restart_db=restart_db, projects=projects,
                          job_profiles=job_profiles, job_root=job_root, pairing=pairing, name=args.name, boot_id=boot_id,
                          agent_instructions=args.agent_instructions),
                     pairing_requests=args.local_port is not None,
                     pairing_pin=pairing_pin)
    if advertisement:
        app.on_startup.append(advertisement.start)
        app.on_cleanup.append(advertisement.close)
    if args.local_port is None:
        web.run_app(app, host=str(args.bind_address), port=args.port, ssl_context=ssl_context, access_log=None)
    else:
        asyncio.run(serve_local_and_network(app, args.local_port, str(args.bind_address), args.port,
                                            ssl_context, args.relay_port))


if __name__ == "__main__":
    main()
