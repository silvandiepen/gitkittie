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
import logging
import os
import pty
import re
import resource
import secrets
import shlex
import signal
import socket
import sqlite3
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
from uuid import UUID

from aiohttp import WSCloseCode, WSMsgType, web
import psutil
from process_tree import ANSWERS, tree_details
from codex_runtime_activity import RESUME_ID, codex_home, rollout_path as codex_rollout_path, resumed_codex_state, resumed_conversation
import job_sandbox
import limit_switch
import limit_switch_host
import tmux_arguments
import agent_launch
import agent_approval
import agent_question
import agent_mode
import agent_stats
import host_version
from agent_launch import MODEL
from native_restart import NativeRestarts
from new_sessions import HOME_DESTINATION, LOGIN_PREFIX, NewSessions, PROJECT_ID, load_projects, tool_search_path
from unattended_restart import UnattendedRestart
from pane_restart import PaneRestarts
from project_jobs import JOB_PREFIX, MAX_PATCH, MAX_TASK, ProjectJobs, load_job_profiles
import conversations
import focus
import preview
import session_git
import session_move_host
import inbox
import inbox_draft
import sidebar_layout
from sidebar_layout import SidebarLayout
from session_git import quick_branch
from report_codex_activity import PROCESS_COMMANDS, agent_on_terminal, process_details
from terminal_pairing import DEVICE_PREFIX, SECRET, PairingStore, SessionAccess, certificate_pin, host_name

MAX_IMAGE = 8 * 1024 * 1024
MAX_IMAGE_CACHE = 64 * 1024 * 1024
# How long a located Claude Code conversation is trusted before the file system is asked again.
CLAUDE_RECHECK_SECONDS = 60
# A permission request can wait for a person for a long time; the hook's facts stay usable that long.
APPROVAL_HOOK_SECONDS = 6 * 3600

SESSION_ID = re.compile(r"\$[0-9]+")
# The close reason clients look for: the session continues as a new one, so look for it instead of retrying.
REPLACED_REASON = "session-replaced"
TOKEN = re.compile(r"[A-Za-z0-9_-]{32,256}")
AGENT_REPORT = re.compile(
    r"([0-9]{1,12}):(running|waiting-for-input|needs-attention|done|idle)"
    r"(?::(claude|codex|gemini|opencode|grok)(?::([0-9]{1,3}):([0-9]{1,3}))?)?"
)
AGENT_COMMANDS = {
    **{command: agent for agent, commands in PROCESS_COMMANDS.items() for command in commands},
    "gemini": "gemini", "opencode": "opencode", "grok": "grok",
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
    "#{s/[\x01-\x1f\x7f]/ /g:pane_current_path}",
    "#{s/[\x01-\x1f\x7f]/ /g:@gitkittie_focus}",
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
    hooked = agent_mode.hook_permission(body.get("permission_mode"))
    request = body.get("approval")
    fresh = isinstance(request, dict) and type(request.get("timestamp")) is int and 0 <= time.time() - request["timestamp"] < APPROVAL_HOOK_SECONDS
    return {
        **({"hook_approval": request} if fresh and name == "claude" else {}),
        "agent_name": name,
        "agent_state": state,
        **({"agent_permission": hooked, "agent_permission_source": "hook"} if hooked else {}),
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
    """Whether Claude Code is the foreground program on the pane's terminal. Kept for a few seconds per pane."""
    def look():
        return any(agent_on_terminal(details, "claude", terminal) and details.foreground
                   for details in tree_details(pane_pid).values())
    return ANSWERS.get(("claude", pane_pid, terminal), look)


def claude_screen_state(output: bytes) -> str | None:
    lines = [line.strip() for line in output.decode("utf-8", errors="replace").splitlines() if line.strip()][-10:]
    for index in range(len(lines) - 2, 1, -1):
        if (re.fullmatch(r"─{4,}", lines[index]) and lines[index - 1].startswith("❯")
                and re.fullmatch(r"─{4,}", lines[index - 2])):
            footer = " ".join(lines[index + 1:])
            if re.search(r"(?:^|·\s+)esc to interrupt(?:\s*·|$)", footer):
                return "running"
            if ("? for shortcuts" in footer or (footer.startswith("⏵") and "shift+tab" in footer)
                    or any(label in footer for label, _ in agent_mode.CLAUDE_LABELS)):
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
    # The agent's permission mode and model, with where the mode was learned: screen, hook or launch.
    agent_permission: str | None = None
    agent_permission_source: str | None = None
    agent_model: str | None = None
    agent_model_label: str | None = None
    # A permission request the agent is showing right now: its tool, command or path, and the choices it offers.
    pending_approval: dict | None = None
    # Questions Codex asked while it keeps working: how many wait, whether the panel is open, and the question texts.
    pending_questions: dict | None = None
    # The agent's own limit-reached message at the bottom of its screen, before it is matched with the usage readings.
    limit_hit: dict | None = None
    last_used_at: int | None = None
    # What the agent is working on, one short line; where it came from (agent, plan or prompt); when (epoch seconds).
    working_on: str | None = None
    working_on_source: str | None = None
    working_on_at: int | None = None
    codex_conversation: tuple[str, Path] | None = None
    # Where the session's active pane is, and the git branch there (read from HEAD, no subprocess).
    directory: str = ""
    branch: str | None = None
    worktree: bool | None = None
    # The active pane's id and process, for finding the dev servers the session started. Never sent.
    pane: str = ""
    pane_pid: int | None = None

    def payload(self):
        body = asdict(self)
        del body["codex_conversation"], body["directory"], body["pane"], body["pane_pid"]
        if self.branch is None:
            del body["branch"], body["worktree"]
        if self.limit_hit is None:
            del body["limit_hit"]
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


# tmux commands that only look. Anything else may change what the next inventory shows.
READ_ONLY_TMUX = {"list-sessions", "list-panes", "list-windows", "list-clients", "capture-pane", "display-message",
                  "show-options", "show-environment", "show-messages", "has-session", "list-commands"}
# The agent screens and process tables behind one inventory are shared by clients asking within this long.
INVENTORY_SECONDS = 1.5
# At most this many tmux children run at once, so a pile of slow requests cannot run the host out of descriptors.
TMUX_CHILDREN = 8


class Tmux:
    def __init__(self, executable: str, sockets: dict[str, str | None], config: Path | None = None, *,
                 share_seconds: float = INVENTORY_SECONDS):
        self.executable = executable
        self.share_seconds = share_seconds
        self.sockets = sockets
        self.config = config
        self.slots = asyncio.Semaphore(TMUX_CHILDREN)
        # Bumped by every command that can change the inventory; a shared look from before it is not reused.
        self.changes = 0
        self.looks: dict[str, tuple[float, int, asyncio.Task]] = {}
        self.focus = focus.TranscriptFocus()

    def command(self, socket: str, *args: str, allow_start=False) -> list[str]:
        path = self.sockets[socket]
        options = ["-f", str(self.config)] if allow_start and self.config else []
        # GUI launches can lack a UTF-8 locale. tmux otherwise replaces the
        # tab separators in its output, which makes the inventory unreadable.
        return [self.executable, "-u", *([] if allow_start else ["-N"]), *options,
                *(["-S", path] if path else []), *args]

    async def run(self, socket: str, *args: str, allow_start=False) -> tuple[int, bytes, bytes]:
        if not args or args[0] not in READ_ONLY_TMUX:
            self.changes += 1
        async with self.slots:
            return await self.spawn(socket, *args, allow_start=allow_start)

    async def spawn(self, socket: str, *args: str, allow_start=False) -> tuple[int, bytes, bytes]:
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
        except asyncio.CancelledError:
            # A client that gave up must not leave a child and its pipes behind.
            if process.returncode is None:
                process.kill()
            raise
        return process.returncode, out, err

    async def inventory(self, socket: str) -> list[Session]:
        """`sessions(read_activity=True)`, shared by requests that arrive within `INVENTORY_SECONDS`.

        One refresh per poll is the cost of the screens and process trees; several clients (the Mac, a phone, a tablet)
        asking at once pay it once. A command that changes tmux ends the sharing. A failure is not kept.
        """
        now = time.monotonic()
        look = self.looks.get(socket)
        if look is None or look[1] != self.changes or now - look[0] >= self.share_seconds:
            task = asyncio.ensure_future(self.sessions(socket, read_activity=True))
            look = self.looks[socket] = (now, self.changes, task)
            task.add_done_callback(lambda done, current=look: self.forget_failed(socket, current, done))
        return await asyncio.shield(look[2])

    def forget_failed(self, socket, look, task):
        failed = task.cancelled() or task.exception() is not None  # reading it also marks it as retrieved
        if failed and self.looks.get(socket) is look:
            del self.looks[socket]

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
        rows = []
        for line in out.decode("utf-8", errors="replace").rstrip("\n").split("\n") if out else []:
            fields = line.split("\t")
            if len(fields) != 17:
                raise web.HTTPServiceUnavailable(text=f"tmux returned an invalid listing for {socket}")
            if not SESSION_ID.fullmatch(fields[0]) or not all(s.isascii() and s.isdecimal() for s in fields[1:6]):
                raise web.HTTPServiceUnavailable(text=f"tmux returned an invalid listing for {socket}")
            rows.append(fields)

        async def describe(fields):
            (identity, pid, started, created, windows, clients, backend_name, label, project,
             report, foreground, terminal, pane_pid, pane, last_activity, directory, focus_report) = fields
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
            hook_approval = activity.pop("hook_approval", None)
            screen_state = {"codex": codex_screen_state, "claude": claude_screen_state}.get(AGENT_COMMANDS.get(foreground))
            conversation = None
            tracked = None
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
                if re.fullmatch(r"%[0-9]+", pane):
                    try:
                        code, screen, _ = await self.run(socket, "capture-pane", "-p", "-e", "-t", pane)
                    except web.HTTPServiceUnavailable:
                        code, screen = 1, b""
                    if code == 0:
                        text = screen.decode("utf-8", errors="replace")
                        activity.update(agent_mode.agent_mode_fields(AGENT_COMMANDS.get(foreground), text))
                        approval = agent_approval.with_hook(agent_approval.detect(AGENT_COMMANDS.get(foreground), text),
                                                            hook_approval)
                        if approval is not None:
                            activity["pending_approval"] = approval.payload()
                        if (asked := agent_question.detect(AGENT_COMMANDS.get(foreground), text)) is not None:
                            if asked.panel == "closed" and tracked is not None:
                                rollout = await asyncio.to_thread(codex_rollout_path, tracked[1], tracked[0])
                                asked = await asyncio.to_thread(agent_question.with_rollout, asked, rollout)
                            activity["pending_questions"] = asked.payload()
                        if (limit := limit_switch.detect(AGENT_COMMANDS.get(foreground), text)) is not None:
                            activity["limit_hit"] = limit
                        if (activity.get("agent_state") is None
                                and (state := screen_state(agent_mode.plain(text).encode())) is not None):
                            if state != "idle" or runtime is None:
                                activity["agent_state"] = state
            if activity.get("subagents_working") and activity.get("agent_state") not in {"waiting-for-input", "needs-attention"}:
                activity["agent_state"] = "running"
            working = {}
            if read_activity and ordinary_pane and activity.get("agent_name") in conversations.AGENTS:
                thread = conversation[0] if conversation else None
                if thread is None and activity.get("agent_name") == "codex":
                    thread = focus.report_session(report)
                working = await asyncio.to_thread(self.focus.working_on, activity["agent_name"], report, thread,
                                                  focus_report, Path.home())
            found = quick_branch(directory) if directory and ordinary_pane else None
            branch = {"branch": found[0], "worktree": found[1]} if found else {}
            return Session(socket, identity, f"{pid}.{started}.{created}", label or backend_name,
                                  int(windows), int(clients), kind="login" if backend_name.startswith(LOGIN_PREFIX) else "tmux",
                                  project=project, backend_name=backend_name,
                                  job_id=job, last_used_at=int(last_activity) if last_activity.isdecimal() else None,
                                  codex_conversation=conversation, directory=directory, pane=pane,
                                  pane_pid=int(pane_pid) if pane_pid.isdecimal() else None, **branch, **working, **activity)

        # Panes are read side by side; `Tmux.run` limits how many tmux and `ps` children run at once.
        return list(await asyncio.gather(*(describe(fields) for fields in rows)))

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
                self.restarts.db.execute("""
                    CREATE TABLE IF NOT EXISTS host_settings (
                        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                        auto_restore INTEGER NOT NULL DEFAULT 0, auto_restore_boot TEXT
                    )
                """)
                if "worktree_root" not in {column[1] for column in self.restarts.db.execute("PRAGMA table_info(host_settings)")}:
                    self.restarts.db.execute("ALTER TABLE host_settings ADD COLUMN worktree_root TEXT")
        self.sidebar = SidebarLayout(self.restarts.db) if self.restarts is not None else None
        self.inbox = inbox.InboxState(self.restarts.db) if self.restarts is not None else None
        self.wait_since = inbox.WaitSince(self.restarts.db) if self.restarts is not None else None
        self.draft_slots = asyncio.Semaphore(2)
        self.draft_timeout = inbox_draft.TIMEOUT
        self.drafting = set()
        self.new_sessions = NewSessions(tmux, projects or {}, self.restarts.db, boot_id, agent_instructions) if may_launch and self.restarts else None
        self.jobs = ProjectJobs(tmux, projects, job_profiles, self.restarts.db, job_root) if job_profiles else None
        self.native_input = asyncio.Lock()
        self.native_restarts = NativeRestarts(native, self.restarts.db, self.native_input) if native and self.restarts else None
        self.viewers: dict[SessionKey, set[Viewer]] = {}
        self.mode_locks: dict[SessionKey, asyncio.Lock] = {}
        self.mode_timing = agent_mode.Timing()
        self.controllers: dict[SessionKey, Viewer] = {}
        self.control_revision = 0
        self.image_directory = None
        self.image_bytes = 0
        self.boot_time = psutil.boot_time()
        self.boot_id = boot_id
        self.unattended = UnattendedRestart()
        self.auto_restore_lock = asyncio.Lock()
        self.claude_checked: dict[tuple[str, str], float] = {}
        self.git_locks: dict[str, asyncio.Lock] = {}
        self.previews = preview.Previews()
        self.moves = session_move_host.SessionMoves(self) if self.new_sessions is not None and self.restarts is not None else None
        self.limit_switching = limit_switch_host.LimitSwitching(self) \
            if self.new_sessions is not None and self.restarts is not None else None
        self.agent_stats = agent_stats.AgentStats(self.stats_path()) if self.new_sessions is not None else None

    def auto_restore_enabled(self):
        row = self.restarts.db.execute("SELECT auto_restore FROM host_settings WHERE singleton = 1").fetchone() \
            if self.restarts is not None else None
        return bool(row and row[0])

    def worktree_setting(self):
        row = self.restarts.db.execute("SELECT worktree_root FROM host_settings WHERE singleton = 1").fetchone() \
            if self.restarts is not None else None
        return (row[0] if row else None) or ""

    async def edit_host_settings(self, request):
        device = self.authenticate(request)
        if not self.may_edit_appearance(request, device):
            raise web.HTTPForbidden(text="This device cannot change the host settings.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid host settings.")
        if not isinstance(body, dict) or not body or not set(body) <= {"auto_restore", "worktree_root", "account_fallbacks", "account_fallback"} \
                or ("auto_restore" in body and not isinstance(body["auto_restore"], bool)) \
                or ("account_fallbacks" in body and "account_fallback" in body) \
                or (({"account_fallbacks", "account_fallback"} & set(body)) and self.limit_switching is None):
            raise web.HTTPBadRequest(text="Invalid host settings.")
        home = self.new_sessions.home if self.new_sessions else Path.home()
        fallbacks = None
        if "account_fallbacks" in body or "account_fallback" in body:
            wanted = body.get("account_fallbacks")
            if "account_fallback" in body:
                # One account's setting changes; the others stay. Mode "off" removes it.
                change = body["account_fallback"]
                if not isinstance(change, dict) or not isinstance(change.get("key"), str):
                    raise web.HTTPBadRequest(text="Invalid host settings.")
                wanted = {**self.limit_switching.store.settings(),
                          change["key"]: {name: value for name, value in change.items() if name != "key"}}
            try:
                fallbacks = await asyncio.to_thread(limit_switch.validate, wanted, home)
            except ValueError as error:
                raise web.HTTPBadRequest(text=str(error))
        root = await asyncio.to_thread(session_git.check_root, body["worktree_root"], home) if "worktree_root" in body else None
        with self.restarts.db:
            self.restarts.db.execute("INSERT OR IGNORE INTO host_settings(singleton) VALUES (1)")
            if "auto_restore" in body:
                self.restarts.db.execute("UPDATE host_settings SET auto_restore = ? WHERE singleton = 1", (int(body["auto_restore"]),))
            if root is not None:
                self.restarts.db.execute("UPDATE host_settings SET worktree_root = ? WHERE singleton = 1", (root or None,))
        if fallbacks is not None:
            self.limit_switching.store.replace(fallbacks)
        return web.json_response({"auto_restore": self.auto_restore_enabled(), **self.worktree_fields(),
                                  **self.fallback_fields()},
                                 headers={"Cache-Control": "no-store"})

    def fallback_fields(self):
        return {"account_fallbacks": self.limit_switching.store.settings()} if self.limit_switching is not None else {}

    def worktree_fields(self):
        home = self.new_sessions.home if self.new_sessions else Path.home()
        return {"worktree_root": str(session_git.effective_root(self.worktree_setting(), home)),
                "worktree_root_custom": bool(self.worktree_setting()),
                "worktree_root_default": str(session_git.effective_root("", home))}

    async def restore_all(self, request):
        device = self.authenticate(request)
        results = await self.new_sessions.restore_interrupted(device)
        return web.json_response({"sessions": results}, headers={"Cache-Control": "no-store"})

    async def forget_session(self, request):
        """Drop a session from the recoverable list (the inbox's Forget on an interrupted session)."""
        device = self.authenticate(request)
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot forget sessions.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid request.")
        identity = body.get("id") if isinstance(body, dict) else None
        if not isinstance(identity, str) or not self.new_sessions.forget(device, identity):
            raise web.HTTPNotFound(text="No such recoverable session.")
        return web.json_response({"id": identity}, headers={"Cache-Control": "no-store"})

    async def automatic_restore(self, failed_sockets=None):
        """On the first complete look at the sockets in a new boot, restore the sessions the last boot lost, once.

        Returns True when this boot has been looked at (restored or not), False when the sockets could not be read yet.
        """
        if self.new_sessions is None or self.restarts is None or not self.boot_id:
            return True
        async with self.auto_restore_lock:
            db = self.restarts.db
            row = db.execute("SELECT auto_restore_boot FROM host_settings WHERE singleton = 1").fetchone()
            if row and row[0] == self.boot_id:
                return True
            if failed_sockets is None:
                results = await asyncio.gather(*(self.tmux.sessions(socket) for socket in self.tmux.sockets),
                                               return_exceptions=True)
                failed_sockets = [result for result in results if isinstance(result, BaseException)]
            if failed_sockets:
                return False
            enabled = self.auto_restore_enabled()
            # The boot counts as handled before anything starts, so a crash or a later change never repeats it.
            with db:
                db.execute("""
                    INSERT INTO host_settings(singleton, auto_restore_boot) VALUES (1, ?)
                    ON CONFLICT(singleton) DO UPDATE SET auto_restore_boot = excluded.auto_restore_boot
                """, (self.boot_id,))
            if enabled:
                await self.new_sessions.restore_interrupted(
                    Device("GitKittie Terminal (automatic restore)", True, shell=True,
                           projects=frozenset(self.new_sessions.projects)))
            return True

    async def remember_claude_conversations(self, sessions):
        """Remember which Claude Code conversation each live managed session runs. The file lookup is throttled."""
        now = time.monotonic()
        for session in sessions:
            key = session.socket, session.backend_name
            if (session.kind != "tmux" or session.agent_name != "claude"
                    or not re.fullmatch(r"gitkittie-[0-9a-f]{32}", session.backend_name)
                    or now - self.claude_checked.get(key, -CLAUDE_RECHECK_SECONDS) < CLAUDE_RECHECK_SECONDS):
                continue
            self.claude_checked[key] = now
            try:
                observed_at = time.time_ns()
                status, data, _ = await self.tmux.run(
                    session.socket, "display-message", "-p", "-t", session.id,
                    "#{pane_pid}\t#{pane_tty}\t#{@gitkittie_agent_state}\t#{pane_current_path}")
                fields = data.decode("utf-8", errors="replace").rstrip("\n").split("\t", 3) if status == 0 else []
                if len(fields) != 4:
                    continue
                path = await asyncio.to_thread(self.conversation_file, session, *fields)
                found = await asyncio.to_thread(conversations.claude_identity, path, Path.home()) if path else None
            except web.HTTPException:
                continue
            if found:
                self.new_sessions.remember_claude(session.socket, session.backend_name, *found, observed_at)

    def may_edit_appearance(self, request, device):
        return self.restarts is not None and (device.manage_host or (
            device.control and device.paired_id is None and device.name == "This Mac"
            and request.remote == "127.0.0.1" and not request.secure
        ))

    def sidebar_payload(self, device):
        return {**self.sidebar.read(), "may_edit": device.control}

    async def sidebar_layout(self, request):
        device = self.authenticate(request)
        if self.sidebar is None:
            raise web.HTTPNotFound(text="This host keeps no sidebar layout.")
        return web.json_response(self.sidebar_payload(device), headers={"Cache-Control": "no-store"})

    async def edit_sidebar_layout(self, request):
        device = self.authenticate(request)
        if self.sidebar is None:
            raise web.HTTPNotFound(text="This host keeps no sidebar layout.")
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot arrange the shared sidebar.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid sidebar layout.")
        if not isinstance(body, dict):
            raise web.HTTPBadRequest(text="Invalid sidebar layout.")
        try:
            self.sidebar.write(body.get("base_revision"), body)
        except sidebar_layout.Invalid as error:
            raise web.HTTPBadRequest(text=str(error))
        except sidebar_layout.Conflict as conflict:
            return web.json_response({**conflict.current, "may_edit": True}, status=409,
                                    headers={"Cache-Control": "no-store"})
        return web.json_response(self.sidebar_payload(device), headers={"Cache-Control": "no-store"})

    def inbox_payload(self, device):
        return {**self.inbox.read(), "may_edit": device.control}

    async def inbox_state(self, request):
        device = self.authenticate(request)
        if self.inbox is None:
            raise web.HTTPNotFound(text="This host keeps no inbox state.")
        return web.json_response(self.inbox_payload(device), headers={"Cache-Control": "no-store"})

    async def edit_inbox_state(self, request):
        device = self.authenticate(request)
        if self.inbox is None:
            raise web.HTTPNotFound(text="This host keeps no inbox state.")
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot change the shared inbox.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid inbox state.")
        if not isinstance(body, dict):
            raise web.HTTPBadRequest(text="Invalid inbox state.")
        try:
            self.inbox.write(body.get("base_revision"), body.get("items"))
        except inbox.Invalid as error:
            raise web.HTTPBadRequest(text=str(error))
        except inbox.Conflict as conflict:
            return web.json_response({**conflict.current, "may_edit": True}, status=409,
                                    headers={"Cache-Control": "no-store"})
        return web.json_response(self.inbox_payload(device), headers={"Cache-Control": "no-store"})

    def draft_account(self, session, path):
        """The Claude account folder a draft runs on: the session's own, else the default one."""
        home = Path.home()
        if session.agent_name == "claude" and path is not None:
            for root in conversations.account_roots("claude", home, "projects"):
                if Path(path).resolve().is_relative_to(root):
                    return root.parent
        folders = agent_launch.account_folders(agent_launch.AGENTS["claude"], home)
        for folder in folders:
            if folder.name == ".claude":
                return folder
        return folders[0] if folders else None

    async def inbox_conversation(self, device, key):
        """The session and the path of its transcript, for the two inbox routes that read it."""
        if key[0] == "iterm2":
            raise web.HTTPNotFound(text="No conversation found for this session.")
        session = await self.tmux.resolve(*key, read_activity=True)
        if not self.can_view(device, session):
            raise web.HTTPForbidden(text="This session belongs to another device.")
        if session.kind != "tmux" or session.agent_name not in conversations.AGENTS:
            raise web.HTTPNotFound(text="No conversation found for this session.")
        status, data, _ = await self.tmux.run(
            session.socket, "display-message", "-p", "-t", session.id,
            "#{pane_pid}\t#{pane_tty}\t#{@gitkittie_agent_state}\t#{pane_current_path}")
        fields = data.decode("utf-8", errors="replace").rstrip("\n").split("\t", 3) if status == 0 else []
        path = await asyncio.to_thread(self.conversation_file, session, *fields) if len(fields) == 4 else None
        if path is None:
            raise web.HTTPNotFound(text="No conversation found for this session.")
        try:
            page = await asyncio.to_thread(conversations.read_page, path, session.agent_name, limit=40)
        except (OSError, conversations.BadOffset):
            raise web.HTTPNotFound(text="No conversation found for this session.")
        return session, path, page["messages"]

    async def inbox_context(self, request):
        """The bounded last turns of a session, for the app to draft a reply with the person's own API key.

        The host only reads its own transcript; it holds no key and calls no model."""
        device = self.authenticate(request)
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot draft replies.")
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        session, _, messages = await self.inbox_conversation(device, key)
        turns = inbox_draft.context_turns(messages)
        if not turns:
            raise web.HTTPNotFound(text="This session has no conversation to answer yet.")
        return web.json_response({"messages": turns, "agent": session.agent_name, "name": session.name},
                                 headers={"Cache-Control": "no-store"})

    async def inbox_draft(self, request):
        """Drafts a reply with the agent CLI on the host: the fallback for a device with no API key.

        It costs tokens on the session's own subscription, so it runs only when the person asks, one at a time per
        session and two at a time on the host."""
        device = self.authenticate(request)
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot draft replies.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid draft request.")
        if not isinstance(body, dict) or not all(isinstance(body.get(k), str) for k in ("socket", "id", "generation")):
            raise web.HTTPBadRequest(text="Invalid draft request.")
        key = (body["socket"], body["id"], body["generation"])
        if key in self.drafting:
            raise web.HTTPConflict(text="A draft for this session is already being written.")
        session, path, messages = await self.inbox_conversation(device, key)
        account = self.draft_account(session, path)
        if account is None:
            raise web.HTTPServiceUnavailable(text="No Claude account on this host to write a draft with.")
        try:
            prompt = inbox_draft.build_prompt(messages)
        except inbox_draft.DraftError as error:
            raise web.HTTPNotFound(text=str(error))
        self.drafting.add(key)
        try:
            async with self.draft_slots:
                text = await inbox_draft.draft(prompt, account, tool_search_path(), timeout=self.draft_timeout)
        except inbox_draft.DraftError as error:
            failure = {503: web.HTTPServiceUnavailable, 504: web.HTTPGatewayTimeout}.get(error.status, web.HTTPBadGateway)
            raise failure(text=str(error))
        finally:
            self.drafting.discard(key)
        return web.json_response({"draft": text, "model": inbox_draft.MODEL, "account": account.name,
                                  "agent": "claude", "same_agent": session.agent_name == "claude"},
                                 headers={"Cache-Control": "no-store"})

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

    async def agent_usage(self, request):
        device = self.authenticate(request)
        if self.new_sessions is None:
            return web.json_response({"accounts": []}, headers={"Cache-Control": "no-store"})
        hidden = [item for item in request.query.get("hidden", "").split(",") if item][:64]
        accounts = await asyncio.to_thread(self.new_sessions.agent_usage, device, hidden)
        if self.limit_switching is not None:
            settings = self.limit_switching.store.settings()
            for account in accounts:
                setting = settings.get(f"{account['agent']}/{account['account']}")
                if setting:
                    account["fallback"] = {**setting, "to_titles": [limit_switch_host.title_of(account["agent"], name)
                                                                    for name in setting["to"]]}
        return web.json_response({"accounts": accounts, "generated_at": int(time.time())},
                                 headers={"Cache-Control": "no-store"})

    def stats_path(self):
        """The statistics file next to the host's state database; in memory for a database that is not a file."""
        try:
            path = self.restarts.db.execute("PRAGMA database_list").fetchone()[2]
        except (sqlite3.Error, AttributeError):
            return ":memory:"
        return Path(path).with_suffix(".stats.sqlite3") if path else ":memory:"

    async def live_transcripts(self, device):
        """{transcript path: (tmux session, display name)} of the agent sessions running on this host right now."""
        results = await asyncio.gather(*(self.tmux.sessions(socket, read_activity=True) for socket in self.tmux.sockets),
                                       return_exceptions=True)
        sessions = [session for result in results if not isinstance(result, BaseException) for session in result
                    if session.kind == "tmux" and session.agent_name in conversations.AGENTS and self.can_view(device, session)]

        async def find(session):
            try:
                status, data, _ = await self.tmux.run(
                    session.socket, "display-message", "-p", "-t", session.id,
                    "#{pane_pid}\t#{pane_tty}\t#{@gitkittie_agent_state}\t#{pane_current_path}")
                fields = data.decode("utf-8", errors="replace").rstrip("\n").split("\t", 3) if status == 0 else []
                path = await asyncio.to_thread(self.conversation_file, session, *fields) if len(fields) == 4 else None
            except web.HTTPException:
                return None
            return (str(path), (session.backend_name, session.name)) if path else None

        return dict(found for found in await asyncio.gather(*(find(session) for session in sessions)) if found)

    async def agent_stats_report(self, request):
        device = self.authenticate(request)
        days = request.query.get("days", str(agent_stats.DEFAULT_DAYS))
        if not (days.isascii() and days.isdecimal() and 1 <= int(days) <= agent_stats.MAX_DAYS):
            raise web.HTTPBadRequest(text="Choose between 1 and 365 days.")
        name = self.appearance()["title"] if self.restarts is not None else self.name
        # The same devices that may see usage may see statistics.
        if self.agent_stats is None or not device.control or not device.session_destinations:
            return web.json_response({"device": name, "generated_at": int(time.time()), "days": [], "sessions": [],
                                      "prices_version": agent_stats.PRICES_VERSION, "complete": True},
                                     headers={"Cache-Control": "no-store"})
        home = self.new_sessions.home
        complete = await asyncio.to_thread(self.agent_stats.refresh, home)
        live = await self.live_transcripts(device)
        await asyncio.to_thread(self.agent_stats.remember_live, live)
        report = await asyncio.to_thread(self.agent_stats.report, home, int(days), live)
        return web.json_response({"device": name, "generated_at": int(time.time()), "complete": complete, **report},
                                 headers={"Cache-Control": "no-store"})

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
            "terminal_host": host_version.running(),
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
        sources = {socket: self.tmux.inventory(socket) for socket in self.tmux.sockets}
        if self.native is not None:
            sources["iterm2"] = self.native_sessions()
        results = await asyncio.gather(*sources.values(), return_exceptions=True)
        sessions, errors, active, live, previewable = [], {}, {}, [], []
        for socket, result in zip(sources, results):
            if isinstance(result, BaseException):
                if not isinstance(result, web.HTTPException):
                    raise result
                errors[socket] = result.text
            else:
                active[socket] = {session.backend_name: (session.last_used_at, session.codex_conversation) for session in result}
                visible = [session for session in result if self.can_view(device, session)]
                sessions.extend(session.payload() for session in visible)
                previewable.extend(visible)
                live.extend(result)
        await self.attach_previews(previewable, sessions)
        if self.new_sessions:
            self.new_sessions.remember_inventory(previously_live, active, observed_at)
            if not errors:
                self.new_sessions.forget_crews({session.backend_name for session in live})
            await self.remember_claude_conversations(live)
            remembered = self.new_sessions.claude_accounts()
            lineages = self.new_sessions.lineages(payload["backend_name"] for payload in sessions)
            for payload in sessions:
                if payload["backend_name"] in lineages:
                    payload["lineage"] = lineages[payload["backend_name"]]
                if payload["backend_name"] in remembered:
                    payload["account"] = remembered[payload["backend_name"]]
                self.fill_launch_choices(payload)
            if self.limit_switching is not None:
                await self.limit_switching.annotate(live, sessions)
            if self.moves is not None:
                moved = self.moves.moved([payload["backend_name"] for payload in sessions if payload.get("backend_name")])
                for payload in sessions:
                    if payload.get("backend_name") in moved:
                        payload["moved_to"] = moved[payload["backend_name"]]
            await self.automatic_restore(failed_sockets=list(errors))
        if self.sidebar is not None and not errors:
            self.sidebar.observe(sessions)
        if self.wait_since is not None:
            self.wait_since.annotate(sessions, complete=not errors)
        if self.inbox is not None and not errors:
            self.inbox.observe(sessions)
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
                                  "agent_info": self.new_sessions.agent_info(device) if self.new_sessions else {},
                                  "agent_instructions": agent_instructions,
                                  "may_setup_agents": self.new_sessions is not None and self.may_edit_appearance(request, device),
                                   "device_stats": self.device_stats(),
                                  "host_name": appearance["title"] if appearance is not None else self.name,
                                  "device": agent_launch.device_name(self.new_sessions.home) if self.new_sessions else None,
                                  "appearance": appearance,
                                  "sidebar": self.sidebar_payload(device) if self.sidebar is not None else None,
                                  "inbox": self.inbox_payload(device) if self.inbox is not None else None,
                                  "may_edit_appearance": self.may_edit_appearance(request, device),
                                  "auto_restore": self.auto_restore_enabled(),
                                  **self.worktree_fields(),
                                  **self.fallback_fields(),
                                  "git_sessions": device.control and self.new_sessions is not None,
                                  "session_move": device.control and self.moves is not None,
                                  "account_switch": device.control and self.limit_switching is not None,
                                  "may_edit_host_settings": self.may_edit_appearance(request, device),
                                  "unattended_restart": await asyncio.to_thread(self.unattended.report),
                                  "image_uploads": device.control, "session_rename": device.control,
                                  "session_close": device.restart or device.close_sessions},
                                 headers={"Cache-Control": "no-store"})

    async def attach_previews(self, sessions, payloads):
        """Add `previews` (local web servers the session started) to the payloads, which are in `sessions` order."""
        found = await asyncio.gather(*(self.previews.for_session(self.tmux, session) for session in sessions),
                                     return_exceptions=True)
        for payload, result in zip(payloads, found):
            if not isinstance(result, BaseException) and result[0]:
                payload["previews"] = result[0]

    async def preview(self, request):
        """Reverse proxy to a dev server the session started: /v1/preview/<socket>~<id>~<generation>/<port>/<path>."""
        device = self.authenticate(request)
        key, port = request.match_info["key"], int(request.match_info["port"])
        parts = key.split("~")
        if len(parts) != 3 or parts[0] == "iterm2" or not 0 < port < 65536:
            raise web.HTTPNotFound(text="This session has no preview.")
        session = await self.tmux.resolve(*parts)
        if not self.can_view(device, session):
            raise web.HTTPForbidden(text="This session belongs to another device.")
        if request.method not in preview.SAFE_METHODS and not device.control:
            raise web.HTTPForbidden(text="This device may only look at the preview.")
        previews, allowed = await self.previews.for_session(self.tmux, session)
        if port not in allowed:
            # A server may have started since the last look; one fresh look before refusing.
            previews, allowed = await self.previews.for_session(self.tmux, session, fresh=True)
        if port not in allowed:
            raise web.HTTPNotFound(text=f"Nothing in this session is listening on port {port}.")
        scheme = next(item["scheme"] for item in previews if item["port"] == port)
        return await self.previews.proxy(request, allowed[port], scheme, key)

    def fill_launch_choices(self, payload):
        """Fall back to what the session was started (or last switched) with when its screen shows no mode."""
        handle = agent_launch.agent_handle(payload.get("agent_name"), self.new_sessions.home)
        if handle is not None:
            payload["agent_handle"] = handle
        record = self.new_sessions.agent_choice(payload["backend_name"])
        if record is None or record.get("tool") != payload.get("agent_name"):
            if handle is not None and (crew := self.new_sessions.crew_of(payload["backend_name"])) is not None:
                payload["crew"] = crew
                payload["agent_handle"] = crew.get("handle") or handle
            return
        if isinstance(record.get("crew"), dict):
            payload["crew"] = record["crew"]
            payload["agent_handle"] = record["crew"].get("handle") or handle
        permission = record.get("permissions")
        if payload.get("agent_permission") is None and permission in agent_mode.permissions_for(record["tool"]):
            payload["agent_permission"], payload["agent_permission_source"] = permission, "launch"
        # Codex shows its model on screen; Claude Code does too, so this only fills an unreadable screen.
        if payload.get("agent_model") is None and isinstance(record.get("model"), str):
            payload["agent_model"] = record["model"]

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
        for key in ("before", "after", "limit", "wait"):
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
            if offsets.get("wait") and "after" in offsets:
                await self.wait_for_conversation(path, offsets["after"], min(offsets["wait"], conversations.MAX_WAIT))
            page = await asyncio.to_thread(
                conversations.read_page, path, session.agent_name, before=offsets.get("before"),
                after=offsets.get("after"), limit=offsets.get("limit", conversations.DEFAULT_LIMIT))
            if query.get("live") == "1":
                page["live"] = await asyncio.to_thread(conversations.read_live, path, session.agent_name)
                if page["live"] is not None:
                    try:
                        spinner = agent_mode.screen_activity(
                            await agent_mode.TmuxPane(self.tmux, session.socket, session.id).screen())
                    except agent_mode.ModeError:
                        spinner = None
                    if spinner is not None:
                        page["live"]["spinner"] = spinner["label"]
                        page["live"]["compacting"] = spinner["compacting"]
        except conversations.BadOffset as error:
            raise web.HTTPBadRequest(text=str(error))
        except OSError:
            raise web.HTTPNotFound(text="No conversation found for this session.")
        return web.json_response(page, headers={"Cache-Control": "no-store"})

    @staticmethod
    async def wait_for_conversation(path, offset, seconds):
        """Hold a request until the conversation file grows past `offset`, so the phone hears of a new record at once
        instead of at its next poll. Returns after `seconds` even when nothing was written."""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + seconds
        while True:
            try:
                if await asyncio.to_thread(conversations.has_lines_after, path, offset):
                    return
            except OSError:
                return
            if loop.time() >= deadline:
                return
            await asyncio.sleep(conversations.WAIT_STEP)

    CONVERSATION_FILE_TTL = 15.0

    def conversation_file(self, session, pane_pid, terminal, report, folder):
        """The agent's transcript for `session`. Finding a Claude transcript inspects the pane's processes and the
        projects folder (about 50-120 ms); the chat asks on every poll and page, so a found path is remembered for a
        few seconds, keyed by everything the search reads. A new transcript (after /clear) changes the report or
        shows within the TTL."""
        key = (session.socket, session.id, pane_pid, terminal, report, folder, session.agent_name,
               session.codex_conversation[0] if session.codex_conversation else None)
        now = time.monotonic()
        cache = self.__dict__.setdefault("_conversation_files", {})
        hit = cache.get(key)
        if hit is not None and now - hit[1] < self.CONVERSATION_FILE_TTL and hit[0].is_file():
            return hit[0]
        found = self._locate_conversation_file(session, pane_pid, terminal, report, folder)
        if found is not None:
            if len(cache) > 256:
                cache.clear()
            cache[key] = (Path(found), now)
        return found

    def _locate_conversation_file(self, session, pane_pid, terminal, report, folder):
        home = Path.home()
        if session.agent_name == "claude":
            process = conversations.claude_process(int(pane_pid), terminal) if pane_pid.isdecimal() else None
            if process is not None and conversations.transcript_from_report(report) is None:
                found = conversations.locate_claude_by_process(home, *process)
                if found is not None:
                    return found
            return conversations.locate_claude(home, report, folder, process[1] if process else None)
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

    async def change_agent_mode(self, request):
        """Change a running agent's permission mode or model with the agent's own controls.

        The device must hold input on the session, exactly as for typing or adding an image."""
        device = self.authenticate(request)
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        controller = self.controllers.get(key)
        if controller is None or controller.device_name != device.name or not device.control:
            raise web.HTTPForbidden(text="Take input control before changing the agent's mode or model.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid mode request.")
        if not isinstance(body, dict) or set(body) - {"permission", "model"} or not ({"permission", "model"} & set(body)):
            raise web.HTTPBadRequest(text="Choose a permission mode or a model.")
        permission, model = body.get("permission"), body.get("model")
        if key[0] == "iterm2":
            raise web.HTTPConflict(text="Change the mode in the terminal: native iTerm2 panes are not supported here.")
        session = await self.tmux.resolve(*key, read_activity=True)
        if session.kind != "tmux" or session.job_id is not None or not self.can_view(device, session):
            raise web.HTTPForbidden(text="This session does not accept mode changes.")
        agent = session.agent_name
        if agent not in ("claude", "codex"):
            raise web.HTTPConflict(text="Neither Claude Code nor Codex is running in this session.")
        if permission is not None and (not isinstance(permission, str) or permission not in agent_mode.permissions_for(agent)):
            raise web.HTTPBadRequest(text="Choose a permission level this agent supports.")
        if model is not None:
            allowed = agent_launch.AGENTS["claude"].models if agent == "claude" else None
            if not isinstance(model, str) or not MODEL.fullmatch(model) or (allowed is not None and model not in allowed):
                raise web.HTTPBadRequest(text="Choose a model from the list.")
        if self.restarts is not None and key in self.restarts.active_sessions:
            raise web.HTTPConflict(text="This session is restarting.")
        lock = self.mode_locks.setdefault(key, asyncio.Lock())
        if lock.locked():
            raise web.HTTPConflict(text="A change is already in progress for this session.")
        async with lock:
            pane = agent_mode.TmuxPane(self.tmux, session.socket, session.id)

            def holding():
                return self.controllers.get(key) is controller and not controller.socket.closed
            done = {}
            try:
                if agent == "claude":
                    # Model first: it needs an empty prompt, which a mode change does not disturb.
                    if model is not None:
                        done["model"] = await agent_mode.change_claude_model(pane, model, self.mode_timing)
                    if permission is not None:
                        done["permission"] = await agent_mode.change_claude_permission(
                            pane, permission, self.mode_timing, still_allowed=holding)
                else:
                    if permission is not None:
                        done["permission"] = await agent_mode.change_codex_permission(
                            pane, permission, self.mode_timing, still_allowed=holding)
                    if model is not None:
                        done["model"] = await agent_mode.change_codex_model(pane, model, self.mode_timing)
            except agent_mode.ModeError as error:
                if self.new_sessions:
                    self.new_sessions.remember_agent_choice(session.backend_name, agent, **{
                        name: body[name] for name in done})
                raise error.http()
            if self.new_sessions:
                self.new_sessions.remember_agent_choice(session.backend_name, agent, **{name: body[name] for name in done})
        target = (await self.tmux.resolve(*key, read_activity=True)).payload()
        if self.new_sessions:
            self.fill_launch_choices(target)
        return web.json_response({"session": target, "changed": done}, headers={"Cache-Control": "no-store"})

    async def change_crew(self, request):
        """Make a running Claude Code or Codex session a crew master or slave on a board, or take it out of its crew.

        The host types the crew skill's command into the agent (who it is, its role, the other members), so it
        catches up, writes or rereads the board's crew page and listens; leaving tells it to stop. A session started
        by Terminal also keeps the role for its restore. Any device that may control sessions can do this, unless
        another device holds the session's input."""
        device = self.authenticate(request)
        if not device.control:
            raise web.HTTPForbidden(text="This device may only watch sessions.")
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        controller = self.controllers.get(key)
        if controller is not None and controller.device_name != device.name and not controller.socket.closed:
            raise web.HTTPConflict(text=f"{controller.device_name} has input on this session.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid crew request.")
        if not isinstance(body, dict) or set(body) - {"crew", "leave"} or ("crew" in body) == ("leave" in body):
            raise web.HTTPBadRequest(text="Give the session a crew role, or the board it leaves.")
        if key[0] == "iterm2":
            raise web.HTTPConflict(text="Native iTerm2 panes can't join a crew from here.")
        session = await self.tmux.resolve(*key, read_activity=True)
        if session.kind != "tmux" or session.job_id is not None or not self.can_view(device, session):
            raise web.HTTPForbidden(text="This session can't join a crew.")
        agent = session.agent_name
        if agent not in agent_launch.CREW_TOOLS:
            raise web.HTTPConflict(text="Neither Claude Code nor Codex is running in this session.")
        home = self.new_sessions.home if self.new_sessions else Path.home()
        if "crew" in body:
            crew = agent_launch.crew_choice(agent, body["crew"])
            # Its own handle on the board: the one it has (or Terminal picked) when free, else the next free number.
            current = self.new_sessions.agent_choice(session.backend_name) if self.new_sessions else None
            current = (current or {}).get("crew") if (current or {}).get("tool") == agent else \
                (self.new_sessions.crew_of(session.backend_name) if self.new_sessions else None)
            wanted = crew.get("handle") or (current or {}).get("handle")
            taken = (await self.new_sessions.crew_handles(session.backend_name))(crew["board"]) if self.new_sessions else set()
            crew["handle"] = agent_launch.crew_handle(agent, home, wanted, taken)
            message = agent_launch.crew_prompt(agent, crew, home)
        else:
            board = body["leave"].strip() if isinstance(body["leave"], str) else ""
            if not board or len(board) > 80 or not board.isprintable():
                raise web.HTTPBadRequest(text="Name the board the session leaves.")
            crew, message = None, agent_launch.crew_leave_prompt(board)
        if self.restarts is not None and key in self.restarts.active_sessions:
            raise web.HTTPConflict(text="This session is restarting.")
        lock = self.mode_locks.setdefault(key, asyncio.Lock())
        if lock.locked():
            raise web.HTTPConflict(text="A change is already in progress for this session.")
        async with lock:
            pane = agent_mode.TmuxPane(self.tmux, session.socket, session.id)
            try:
                await pane.text(message)
                await asyncio.sleep(0.15)
                await pane.keys("Enter")
            except agent_mode.ModeError as error:
                raise error.http()
        remembered = bool(self.new_sessions) and self.new_sessions.remember_crew(session.backend_name, agent, crew)
        target = (await self.tmux.resolve(*key, read_activity=True)).payload()
        if self.new_sessions:
            self.fill_launch_choices(target)
        return web.json_response({"session": target, "remembered": remembered}, headers={"Cache-Control": "no-store"})

    async def answer_approval(self, request):
        """Approve or decline the permission request an agent is showing, with the agent's own keys.

        The device must hold input on the session, as for typing. Keys are sent only while the same request is on
        screen, and the answer counts only once that request has gone."""
        device = self.authenticate(request)
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        controller = self.controllers.get(key)
        if controller is None or controller.device_name != device.name or not device.control:
            raise web.HTTPForbidden(text="Take input control before answering the agent's request.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid approval request.")
        if (not isinstance(body, dict) or set(body) - {"approval_id", "choice", "note"}
                or not isinstance(body.get("approval_id"), str) or not isinstance(body.get("choice"), str)
                or not re.fullmatch(r"[0-9a-f]{16}", body["approval_id"]) or not re.fullmatch(r"[1-9]", body["choice"])):
            raise web.HTTPBadRequest(text="Choose one of the request's options.")
        if key[0] == "iterm2":
            raise web.HTTPConflict(text="Answer in the terminal: native iTerm2 panes are not supported here.")
        session = await self.tmux.resolve(*key, read_activity=True)
        if session.kind != "tmux" or session.job_id is not None or not self.can_view(device, session):
            raise web.HTTPForbidden(text="This session does not accept answers.")
        agent = session.agent_name
        if agent not in ("claude", "codex"):
            raise web.HTTPConflict(text="Neither Claude Code nor Codex is running in this session.")
        try:
            note = agent_approval.clean_note(body["note"]) if body.get("note") is not None else None
        except agent_mode.ModeError as error:
            raise error.http()
        if self.restarts is not None and key in self.restarts.active_sessions:
            raise web.HTTPConflict(text="This session is restarting.")
        lock = self.mode_locks.setdefault(key, asyncio.Lock())
        if lock.locked():
            raise web.HTTPConflict(text="An answer is already being sent for this session.")
        async with lock:
            pane = agent_mode.TmuxPane(self.tmux, session.socket, session.id)
            try:
                await agent_approval.answer(
                    pane, agent, body["approval_id"], body["choice"], note, self.mode_timing,
                    still_allowed=lambda: self.controllers.get(key) is controller and not controller.socket.closed)
            except agent_mode.ModeError as error:
                raise error.http()
        target = (await self.tmux.resolve(*key, read_activity=True)).payload()
        if self.new_sessions:
            self.fill_launch_choices(target)
        return web.json_response({"session": target, "choice": body["choice"]}, headers={"Cache-Control": "no-store"})

    async def answer_questions(self, request):
        """Open, answer, skip or put away the questions Codex asks while it keeps working.

        Same authorization as an approval: the device must hold input on the session. Codex shows these questions
        in a panel that Shift+Left opens, which a phone cannot press, so the host presses it. Keys are sent only
        while the same questions are on screen, and an answer counts only once Codex has moved on."""
        device = self.authenticate(request)
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        controller = self.controllers.get(key)
        if controller is None or controller.device_name != device.name or not device.control:
            raise web.HTTPForbidden(text="Take input control before answering the agent's questions.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid question request.")
        if (not isinstance(body, dict) or set(body) - {"pending_id", "action", "choice", "text"}
                or not isinstance(body.get("pending_id"), str) or not re.fullmatch(r"[0-9a-f]{16}", body["pending_id"])
                or body.get("action") not in agent_question.ACTIONS
                or (body.get("choice") is not None and (type(body["choice"]) is not int or not 1 <= body["choice"] <= 20))
                or (body.get("text") is not None and not isinstance(body["text"], str))
                or (body["action"] != "answer" and (body.get("choice") is not None or body.get("text") is not None))):
            raise web.HTTPBadRequest(text="Choose an option or write an answer.")
        if key[0] == "iterm2":
            raise web.HTTPConflict(text="Answer in the terminal: native iTerm2 panes are not supported here.")
        session = await self.tmux.resolve(*key, read_activity=True)
        if session.kind != "tmux" or session.job_id is not None or not self.can_view(device, session):
            raise web.HTTPForbidden(text="This session does not accept answers.")
        agent = session.agent_name
        if agent != "codex":
            raise web.HTTPConflict(text="Codex is not running in this session.")
        if self.restarts is not None and key in self.restarts.active_sessions:
            raise web.HTTPConflict(text="This session is restarting.")
        lock = self.mode_locks.setdefault(key, asyncio.Lock())
        if lock.locked():
            raise web.HTTPConflict(text="An answer is already being sent for this session.")
        async with lock:
            pane = agent_mode.TmuxPane(self.tmux, session.socket, session.id)
            try:
                text = agent_question.clean_text(body["text"]) if body.get("text") is not None else None
                await agent_question.answer(
                    pane, agent, body["pending_id"], body["action"], body.get("choice"), text, self.mode_timing,
                    still_allowed=lambda: self.controllers.get(key) is controller and not controller.socket.closed)
            except agent_mode.ModeError as error:
                raise error.http()
        target = (await self.tmux.resolve(*key, read_activity=True)).payload()
        if self.new_sessions:
            self.fill_launch_choices(target)
        return web.json_response({"session": target, "action": body["action"]}, headers={"Cache-Control": "no-store"})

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
            if self.limit_switching is not None and self.new_sessions and session.backend_name:
                self.limit_switching.store.clear_pending(
                    self.new_sessions.lineages([session.backend_name]).get(session.backend_name, session.backend_name))
            await self.kill_session(session, observed_at)
        return web.json_response({"closed": True}, headers={"Cache-Control": "no-store"})

    # ---- Git for a session: worktree, changes, commit, push ----

    async def git_session(self, request, device):
        """Resolve the session named in the query to (session, folder, recorded worktree)."""
        if not device.control or self.new_sessions is None:
            raise web.HTTPForbidden(text="This device cannot use git in sessions.")
        key = tuple(request.query.get(field, "") for field in ("socket", "id", "generation"))
        if key[0] == "iterm2":
            raise web.HTTPConflict(text="Git is available for tmux sessions only.")
        session = await self.tmux.resolve(*key)
        if session.kind != "tmux" or session.job_id is not None or not self.can_view(device, session):
            raise web.HTTPForbidden(text="This session has no git changes view.")
        recorded = self.new_sessions.recorded_worktree(session.backend_name)
        folder = Path(recorded["path"]) if recorded and Path(recorded["path"]).is_dir() else Path(session.directory)
        if not session.directory and not recorded:
            raise web.HTTPConflict(text="The host could not read this session's folder.")
        return session, folder, recorded

    def git_lock(self, folder):
        return self.git_locks.setdefault(str(folder), asyncio.Lock())

    async def worktree_plan(self, request):
        device = self.authenticate(request)
        if self.new_sessions is None:
            raise web.HTTPForbidden(text="This device cannot start sessions.")
        branch = request.query.get("branch") or None
        plan = await self.new_sessions.worktree_plan(device, request.query.get("project"), request.query.get("path"), branch,
                                                     request.query.get("base") or None)
        return web.json_response(plan, headers={"Cache-Control": "no-store"})

    async def session_git_summary(self, request):
        device = self.authenticate(request)
        _, folder, recorded = await self.git_session(request, device)
        result = await asyncio.to_thread(session_git.summary, folder, recorded, tool_search_path())
        return web.json_response({**result, "worktree_info": recorded}, headers={"Cache-Control": "no-store"})

    async def session_git_diff(self, request):
        device = self.authenticate(request)
        _, folder, _ = await self.git_session(request, device)
        area, name = request.query.get("area", ""), request.query.get("file", "")
        if area not in {"staged", "unstaged", "untracked"} or not name or len(name) > 4096 or "\x00" in name:
            raise web.HTTPBadRequest(text="Choose a changed file.")
        result = await asyncio.to_thread(session_git.file_diff, folder, name, area, tool_search_path())
        return web.json_response(result, headers={"Cache-Control": "no-store"})

    async def session_git_commit(self, request):
        device = self.authenticate(request)
        _, folder, _ = await self.git_session(request, device)
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Enter a commit message.")
        message = body.get("message") if isinstance(body, dict) else None
        async with self.git_lock(folder):
            sha = await asyncio.to_thread(session_git.commit_all, folder, message, tool_search_path())
        return web.json_response({"commit": sha}, headers={"Cache-Control": "no-store"})

    async def session_git_push(self, request):
        device = self.authenticate(request)
        _, folder, _ = await self.git_session(request, device)
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Push needs the GitPont credential context.")
        async with self.git_lock(folder):
            result = await asyncio.to_thread(session_git.push, folder, body, tool_search_path())
        return web.json_response(result, headers={"Cache-Control": "no-store"})

    async def session_worktree_remove(self, request):
        device = self.authenticate(request)
        if not (device.restart or device.close_sessions):
            raise web.HTTPForbidden(text="This device cannot close sessions, and removing a worktree ends its session.")
        session, folder, recorded = await self.git_session(request, device)
        if recorded is None:
            raise web.HTTPConflict(text="Only worktrees that Terminal created can be removed here.")
        try:
            body = await request.json()
        except ValueError:
            body = None
        if not isinstance(body, dict) or not all(isinstance(body.get(name, False), bool)
                                                 for name in ("force", "delete_branch", "confirm_unpushed")):
            raise web.HTTPBadRequest(text="Invalid worktree removal.")
        path = tool_search_path()
        async with self.git_lock(folder):
            state = await asyncio.to_thread(session_git.removal_check, folder, recorded.get("base"), path)
            if state["dirty"] and not body.get("force"):
                return web.json_response({**state, "refused": "uncommitted",
                                          "message": f"{state['dirty']} file(s) have uncommitted changes."}, status=409)
            if body.get("delete_branch") and state["unpushed"] and not body.get("confirm_unpushed"):
                return web.json_response({**state, "refused": "unpushed",
                                          "message": f"{state['unpushed']} commit(s) are not pushed anywhere."}, status=409)
            observed_at = time.time_ns()
            await self.kill_session(session, observed_at)
            result = await asyncio.to_thread(
                session_git.remove_worktree, recorded["repo_root"], recorded["path"], recorded["branch"],
                force=bool(body.get("force")), delete_branch=bool(body.get("delete_branch")), path=path)
        return web.json_response({"removed": True, **state, **result}, headers={"Cache-Control": "no-store"})

    async def worktree_remove(self, request):
        """Remove a worktree this host created once no session runs in it. Never closes a session: it refuses instead."""
        device = self.authenticate(request)
        if not device.control or self.new_sessions is None:
            raise web.HTTPForbidden(text="This device cannot remove worktrees.")
        try:
            body = await request.json()
        except ValueError:
            body = None
        if not isinstance(body, dict) or not isinstance(body.get("path"), str) or not all(
                isinstance(body.get(name, False), bool) for name in ("force", "delete_branch", "confirm_unpushed")):
            raise web.HTTPBadRequest(text="Invalid worktree removal.")
        records = self.new_sessions.worktree_records(body["path"])
        if not records:
            raise web.HTTPNotFound(text="Terminal did not create a worktree at that path.")
        recorded = records[-1][1]
        folder = Path(recorded["path"])
        running = []
        for socket in self.tmux.sockets:
            for session in await self.tmux.sessions(socket):
                inside = session.directory and (Path(session.directory) == folder or folder in Path(session.directory).parents)
                if inside or session.backend_name in {f"gitkittie-{identity}" for identity, _ in records}:
                    running.append(session)
        if running:
            raise web.HTTPConflict(text="A session is still running in this worktree. End it first.")
        path = tool_search_path()
        async with self.git_lock(folder):
            if not folder.is_dir():
                raise web.HTTPConflict(text="That worktree folder no longer exists on the host.")
            state = await asyncio.to_thread(session_git.removal_check, folder, recorded.get("base"), path)
            if state["dirty"] and not body.get("force"):
                return web.json_response({**state, "refused": "uncommitted",
                                          "message": f"{state['dirty']} file(s) have uncommitted changes."}, status=409)
            if body.get("delete_branch") and state["unpushed"] and not body.get("confirm_unpushed"):
                return web.json_response({**state, "refused": "unpushed",
                                          "message": f"{state['unpushed']} commit(s) are not pushed anywhere."}, status=409)
            result = await asyncio.to_thread(
                session_git.remove_worktree, recorded["repo_root"], recorded["path"], recorded["branch"],
                force=bool(body.get("force")), delete_branch=bool(body.get("delete_branch")), path=path)
            self.new_sessions.forget_worktree(recorded["path"])
        return web.json_response({"removed": True, **state, **result}, headers={"Cache-Control": "no-store"})

    async def kill_session(self, session, observed_at):
        # Check the generation again inside tmux before killing the session.
        matches = f"#{{==:#{{pid}}.#{{start_time}}.#{{session_created}},{session.generation}}}"
        code, output, _ = await self.tmux.run(session.socket, "if-shell", "-F", "-t", session.id, matches,
                                             f"kill-session -t '{session.id}'", "display-message -p stale")
        if code or output.strip():
            raise web.HTTPConflict(text="This session changed or could not be closed. Refresh the session list.")
        if self.new_sessions:
            self.new_sessions.remember_closed(session, observed_at)

    async def continue_on_account(self, request):
        """Continue a Claude Code session on another signed-in account of the same agent, then close the old session."""
        device = self.authenticate(request)
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot continue sessions on another account.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid account request.")
        if not isinstance(body, dict) or self.new_sessions is None:
            raise web.HTTPBadRequest(text="Invalid account request.")
        key = tuple(body.get(field) for field in ("socket", "id", "generation"))
        account = body.get("account")
        if not all(isinstance(item, str) for item in (*key, account)):
            raise web.HTTPBadRequest(text="Choose a session and an account.")
        try:
            identity = UUID(body["request_id"]).hex
        except (KeyError, ValueError, TypeError, AttributeError):
            raise web.HTTPBadRequest(text="A request ID is required.")
        sessions = self.new_sessions
        recorded = sessions.recorded_request(device, identity)
        if recorded is not None:
            result = await asyncio.shield(recorded) if isinstance(recorded, asyncio.Task) else recorded
            if result.get("state") != "created":
                raise web.HTTPConflict(text=result.get("message") or "The session could not be started on that account.")
            return web.json_response(await self.finish_account_change(key, result), headers={"Cache-Control": "no-store"})
        if key[0] == "iterm2":
            raise web.HTTPConflict(text="Only tmux sessions can continue on another account.")
        session = await self.tmux.resolve(*key, read_activity=True)
        controller = self.controllers.get(key)
        if (session.kind != "tmux" or session.job_id is not None or not self.can_view(device, session)
                or (controller is not None and controller.device_name != device.name)):
            raise web.HTTPForbidden(text="This device cannot change the account of this session.")
        home = sessions.home
        accounts = {item["id"] for item in agent_launch.accounts("claude", home)}
        if account not in accounts:
            raise web.HTTPBadRequest(text="That account is unavailable on this host.")
        if session.agent_name != "claude":
            raise web.HTTPConflict(text="Only Claude Code sessions can continue on another account.")
        status, data, _ = await self.tmux.run(
            session.socket, "display-message", "-p", "-t", session.id,
            "#{pane_pid}\t#{pane_tty}\t#{@gitkittie_agent_state}\t#{pane_current_path}")
        fields = data.decode("utf-8", errors="replace").rstrip("\n").split("\t", 3) if status == 0 else []
        path = await asyncio.to_thread(self.conversation_file, session, *fields) if len(fields) == 4 else None
        found = await asyncio.to_thread(conversations.claude_identity, path, home) if path else None
        if found is None:
            raise web.HTTPConflict(text="No Claude Code conversation was found for this session.")
        conversation, current = found
        if account == current:
            raise web.HTTPBadRequest(text="The session already runs on that account.")
        if session.agent_state == "running" or session.subagents_working:
            raise web.HTTPConflict(text="The agent is working. Wait until it is idle.")
        # Without activity hooks the host has no reported state. Claude Code's own process file still says.
        process = await asyncio.to_thread(conversations.claude_process, int(fields[0]), fields[1]) if fields[0].isdecimal() else None
        if process is not None and await asyncio.to_thread(conversations.claude_busy, home, *process):
            raise web.HTTPConflict(text="The agent is working. Wait until it is idle.")
        folder = Path(fields[3]).resolve()
        if conversations.project_slug(folder) != Path(path).resolve().parent.name:
            raise web.HTTPConflict(text="The conversation does not belong to the folder of this session.")
        project_id = self.account_project(device, session, folder)
        # The same checks a new session uses: the device may start sessions in this project and folder.
        sessions.folder(device, project_id, str(folder))
        model, permissions = sessions.claude_choices(session.backend_name)
        record = json.dumps({"tool": "claude", "model": model, "permissions": permissions, "account": account},
                            sort_keys=True)
        title = (session.name.strip() or "Claude")[:80]
        try:
            await asyncio.to_thread(conversations.copy_claude_conversation, home, path, account)
        except conversations.CopyRefused as error:
            raise web.HTTPConflict(text=str(error))
        started = await sessions.request(device, {"request_id": identity, "project": project_id, "title": title},
                                         {"folder": str(folder), "agent": record, "session": conversation,
                                          "account": account})
        if started.get("state") != "created":
            raise web.HTTPConflict(text=started.get("message") or "The session could not be started on that account.")
        return web.json_response(await self.finish_account_change(key, started), headers={"Cache-Control": "no-store"})

    def account_project(self, device, session, folder):
        projects = self.new_sessions.projects
        if session.project in projects and session.project in device.session_destinations:
            return session.project
        for project_id, project in sorted(projects.items()):
            if (project_id != HOME_DESTINATION and project_id in device.session_destinations
                    and project.socket == session.socket and folder.is_relative_to(project.directory)):
                return project_id
        if HOME_DESTINATION in device.session_destinations and HOME_DESTINATION in projects \
                and projects[HOME_DESTINATION].socket == session.socket:
            return HOME_DESTINATION
        raise web.HTTPForbidden(text="This device cannot start sessions in the folder of this session.")

    async def finish_account_change(self, key, started):
        """Close the old session once the new one is up. A failure to close never undoes the new session."""
        result = {"session": started["session"], "closed": False}
        try:
            old = await self.tmux.resolve(*key, read_activity=True)
        except web.HTTPException:
            return {**result, "closed": True}
        try:
            await self.kill_session(old, time.time_ns())
            result["closed"] = True
        except web.HTTPException as error:
            result["message"] = (error.text or "The previous session could not be closed.")
        return result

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
            try:
                await ws.close()
            except ConnectionError:
                pass  # the client is gone: there is nobody to say goodbye to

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

    async def close_viewers(self, key: "SessionKey", reason: str = REPLACED_REASON):
        """End every device's attachment to a session that continues as another one (an account switch).

        The clients read the close reason and look for the successor instead of retrying a session that is gone,
        so no device keeps a frozen screen it cannot type in."""
        for viewer in list(self.viewers.get(key, ())):
            try:
                await asyncio.wait_for(viewer.socket.close(code=WSCloseCode.GOING_AWAY, message=reason.encode()), timeout=2)
            except (ConnectionError, TimeoutError):
                pass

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
    app.router.add_post("/v1/session-agent-mode", host.change_agent_mode)
    app.router.add_post("/v1/session-crew", host.change_crew)
    app.router.add_post("/v1/session-approval", host.answer_approval)
    app.router.add_post("/v1/session-questions", host.answer_questions)
    app.router.add_post("/v1/session-account", host.continue_on_account)
    if host.limit_switching is not None:
        app.router.add_post("/v1/session-limit-switch", host.limit_switching.request)
        app.on_startup.append(host.limit_switching.start)
        app.on_cleanup.append(host.limit_switching.stop)
    if host.moves is not None:
        session_move_host.mount(app, host)
    app.router.add_post("/v1/host-appearance", host.edit_appearance)
    app.router.add_post("/v1/inbox-draft", host.inbox_draft)
    app.router.add_get("/v1/inbox-context", host.inbox_context, allow_head=False)
    app.router.add_get("/v1/inbox-state", host.inbox_state)
    app.router.add_put("/v1/inbox-state", host.edit_inbox_state)
    app.router.add_get("/v1/sidebar-layout", host.sidebar_layout)
    app.router.add_put("/v1/sidebar-layout", host.edit_sidebar_layout)
    app.router.add_post("/v1/agent-setup", host.agent_setup)
    app.router.add_get("/v1/agent-usage", host.agent_usage, allow_head=False)
    app.router.add_get("/v1/agent-stats", host.agent_stats_report, allow_head=False)
    app.router.add_post("/v1/host-settings", host.edit_host_settings)
    app.router.add_get("/v1/worktree-plan", host.worktree_plan, allow_head=False)
    app.router.add_get("/v1/session-git", host.session_git_summary, allow_head=False)
    app.router.add_get("/v1/session-git-diff", host.session_git_diff, allow_head=False)
    app.router.add_post("/v1/session-git-commit", host.session_git_commit)
    app.router.add_post("/v1/session-git-push", host.session_git_push)
    app.router.add_post("/v1/session-worktree-remove", host.session_worktree_remove)
    app.router.add_post("/v1/worktrees/remove", host.worktree_remove)
    app.router.add_route("*", r"/v1/preview/{key}/{port:\d{1,5}}{tail:(?:/.*)?}", host.preview)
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
                if not any(viewer.paired_id is not None for viewers in host.viewers.values() for viewer in viewers):
                    continue  # nobody paired is attached: nothing to revoke, so no database look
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
        app.router.add_post("/v1/sessions/restore-all", host.restore_all)
        app.router.add_post("/v1/sessions/forget", host.forget_session)
        app.router.add_get("/v1/session-directories", host.session_directories, allow_head=False)
        app.router.add_get("/v1/session-matches", host.matching_sessions, allow_head=False)

        async def reconcile_sessions(_app):
            await host.new_sessions.reconcile_replacements()

        app.on_startup.append(reconcile_sessions)

        async def restore_after_restart(app):
            async def attempt():
                # tmux can need a moment after a restart. Stop once the boot has been looked at.
                for _ in range(40):
                    if await host.automatic_restore():
                        return
                    await asyncio.sleep(15)

            task = asyncio.create_task(attempt())
            yield
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

        app.cleanup_ctx.append(restore_after_restart)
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
    app.on_cleanup.append(lambda _app: host.previews.close())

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


# aiohttp sets SO_KEEPALIVE when a connection is made. On macOS that fails with EINVAL when the client has already reset
# the connection (a request it gave up on), which aborted the connection setup and logged a traceback each time.
# Dead peers are found without it: attachments ping every 20 s and idle HTTP connections are closed after the
# keep-alive timeout.
SERVER_OPTIONS = {"tcp_keepalive": False}
TAILNET = ipaddress.ip_network("100.64.0.0/10")
INTERFACE_POLL_SECONDS = 5


def network_addresses(addresses=None, stats=None):
    """IPv4 addresses the network listener should serve: this Mac's LAN (up `en*` interfaces, no link-local) and its
    Tailscale address (100.64.0.0/10, on a `utun*` interface). Sorted, so a change is easy to see."""
    addresses = psutil.net_if_addrs() if addresses is None else addresses
    stats = psutil.net_if_stats() if stats is None else stats
    found = set()
    for name, entries in addresses.items():
        if name not in stats or not stats[name].isup:
            continue
        for entry in entries:
            if entry.family != socket.AF_INET:
                continue
            try:
                address = ipaddress.ip_address(entry.address)
            except ValueError:
                continue
            if address.is_link_local or address.is_loopback:
                continue
            if address in TAILNET or name.startswith("en"):
                found.add(str(address))
    return sorted(found)


class NetworkSites:
    """The network listener on every address `wanted()` names, kept in step with the interfaces.

    The helper used to bind the one LAN address it saw at start. A tailnet client (or any device away from home) was
    refused, and a changed LAN address left a dead binding until the helper restarted. Addresses that appear get a
    site, addresses that go away lose theirs, and one that cannot be bound yet is tried again on the next look.
    """

    def __init__(self, runner, port, tls, wanted, start=None):
        self.runner, self.port, self.tls, self.wanted = runner, port, tls, wanted
        self.sites: dict[str, web.TCPSite] = {}
        self.start = start or self.start_site

    async def start_site(self, address):
        site = web.TCPSite(self.runner, address, self.port, ssl_context=self.tls)
        await site.start()
        return site

    async def sync(self):
        wanted = set(self.wanted())
        for address in sorted(self.sites.keys() - wanted):
            await self.sites.pop(address).stop()
            logging.getLogger("terminal_host").info("stopped serving on %s", address)
        for address in sorted(wanted - self.sites.keys()):
            try:
                self.sites[address] = await self.start(address)
                logging.getLogger("terminal_host").info("serving on %s", address)
            except OSError as error:
                logging.getLogger("terminal_host").warning("cannot serve on %s yet: %s", address, error)

    async def follow(self, interval=INTERFACE_POLL_SECONDS):
        while True:
            await self.sync()
            await asyncio.sleep(interval)


async def serve_local_and_network(app, local_port, address, port, tls, relay_port=None, follow=None):
    """Serve loopback and the network. With `follow` (a function returning the addresses to serve) the network sites
    follow the interfaces; otherwise the one `address` is bound."""
    runner = web.AppRunner(app, access_log=None, **SERVER_OPTIONS)
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(signum, stop.set)
    following = None
    try:
        await runner.setup()
        await web.TCPSite(runner, "127.0.0.1", local_port).start()
        if follow is None:
            await web.TCPSite(runner, address, port, ssl_context=tls).start()
        else:
            sites = NetworkSites(runner, port, tls, follow)
            await sites.sync()
            following = asyncio.create_task(sites.follow())
        if relay_port is not None:
            await web.TCPSite(runner, "127.0.0.1", relay_port).start()
        await stop.wait()
    finally:
        if following is not None:
            following.cancel()
            await asyncio.gather(following, return_exceptions=True)
        await runner.cleanup()
        for signum in (signal.SIGINT, signal.SIGTERM):
            loop.remove_signal_handler(signum)


def raise_descriptor_limit():
    """launchd starts the helper with a soft limit of 256 open files. Each tmux child, `ps` and connection takes
    several, so a burst of requests could use them all and fail anything that opens a file, even a database write.
    Take what the hard limit allows, up to 4096."""
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    wanted = 4096 if hard == resource.RLIM_INFINITY else min(hard, 4096)
    if soft != resource.RLIM_INFINITY and soft < wanted:
        try:
            resource.setrlimit(resource.RLIMIT_NOFILE, (wanted, hard))
        except (ValueError, OSError) as error:
            logging.getLogger("terminal_host").warning("could not raise the open-file limit from %s: %s", soft, error)
    return resource.getrlimit(resource.RLIMIT_NOFILE)[0]


def main(argv=None, *, boot_id=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--credentials", type=Path)
    parser.add_argument("--name", type=host_name, help="Display name reported to paired clients")
    parser.add_argument("--pairing-store", type=Path, help="Private database for one-time device pairing")
    parser.add_argument("--port", type=int, default=47822)
    parser.add_argument("--local-port", type=int, help="Also listen for the local Mac on loopback")
    parser.add_argument("--relay-port", type=int, help="Listen for a private HTTPS proxy on loopback")
    parser.add_argument("--bind-address", type=ipaddress.ip_address, default="127.0.0.1")
    parser.add_argument("--follow-interfaces", action="store_true",
                        help="Serve the network listener on every LAN and Tailscale address, as they change")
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
    raise_descriptor_limit()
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
        web.run_app(app, host=str(args.bind_address), port=args.port, ssl_context=ssl_context, access_log=None,
                    **SERVER_OPTIONS)
    else:
        asyncio.run(serve_local_and_network(app, args.local_port, str(args.bind_address), args.port,
                                            ssl_context, args.relay_port,
                                            follow=(lambda: network_addresses() or [str(args.bind_address)])
                                            if args.follow_interfaces else None))


if __name__ == "__main__":
    main()
