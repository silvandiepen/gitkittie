"""Read the lifecycle of an explicitly resumed local Codex conversation."""

import json
import os
import re
import sqlite3
import stat
import time
from contextlib import closing
from datetime import datetime
from functools import lru_cache
from pathlib import Path
from threading import Lock
from typing import NamedTuple

import psutil

from process_tree import ANSWERS, tree_details
from report_codex_activity import agent_on_terminal

RESUME_ID = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
STATE_DB = re.compile(r"state_(\d+)\.sqlite")
LIFECYCLE = {"task_started": "running", "task_complete": "done", "turn_aborted": "idle"}
MAX_TAIL_BYTES = 64 * 1024 * 1024
LIFECYCLE_FIELD = re.compile(rb'"type"\s*:\s*"(?:task_started|task_complete|turn_aborted)"')
ACTIVE_FRESHNESS = 300


class CodexLifecycle(NamedTuple):
    state: str
    timestamp: float | None = None


def codex_home(pid):
    try:
        override = psutil.Process(pid).environ().get("CODEX_HOME")
        if override:
            path = Path(override)
            if not path.is_absolute():
                path = Path(psutil.Process(pid).cwd()) / path
            return path.resolve()
        return Path.home() / ".codex"
    except (OSError, RuntimeError, psutil.Error):
        return None


def resumed_conversation(pane_pid, terminal):
    """The Codex thread and home a pane's foreground `codex resume <id>` runs. Kept for a few seconds per pane."""
    return ANSWERS.get(("codex", pane_pid, terminal), lambda: look_for_resumed(pane_pid, terminal))


def look_for_resumed(pane_pid, terminal):
    try:
        for pid, details in tree_details(pane_pid).items():
            if not agent_on_terminal(details, "codex", terminal) or not details.foreground:
                continue
            argv = psutil.Process(pid).cmdline()
            for command, thread in zip(argv[1:], argv[2:]):
                if command == "resume" and RESUME_ID.fullmatch(thread):
                    if (home := codex_home(pid)) is not None:
                        return thread, home
    except psutil.Error:
        return None
    return None


def rollout_path(home, thread):
    try:
        databases = [(int(match[1]), path) for path in home.glob("state_*.sqlite")
                     if (match := STATE_DB.fullmatch(path.name))]
        if not databases:
            return None
        path = max(databases)[1]
        if path.stat().st_uid != os.getuid():
            return None
        with closing(sqlite3.connect(path.absolute().as_uri() + "?mode=ro", uri=True, timeout=0.15)) as db:
            row = db.execute("SELECT rollout_path FROM threads WHERE id = ?", (thread,)).fetchone()
        if not row:
            return None
        rollout = Path(row[0]).resolve()
        if rollout.is_relative_to((home / "sessions").resolve()):
            return rollout
    except (OSError, sqlite3.Error, ValueError):
        return None
    return None


class LifecycleReader:
    def __init__(self):
        self.lock = Lock()
        self.identity = None
        self.offset = 0
        self.state = None

    def read(self, path):
        with self.lock, path.open("rb") as events:
            attributes = os.fstat(events.fileno())
            identity = (attributes.st_dev, attributes.st_ino)
            size = attributes.st_size
            first = max(0, size - MAX_TAIL_BYTES)
            if self.identity != identity or not first <= self.offset <= size:
                self.offset = first
                self.state = None
                self.identity = identity
                events.seek(first)
                if first:
                    events.seek(first - 1)
                    if events.read(1) != b"\n":
                        events.readline(size - first)
                    self.offset = events.tell()

            events.seek(self.offset)
            tail = events.read(size - self.offset)
            complete = tail.rfind(b"\n") + 1
            self.offset += complete
            self.state = lifecycle_in(tail[:complete]) or self.state
            return self.state


@lru_cache(maxsize=24)
def reader_for(path):
    return LifecycleReader()


def lifecycle_in(tail):
    candidates = list(LIFECYCLE_FIELD.finditer(tail))
    previous_start = len(tail)
    for candidate in reversed(candidates):
        if candidate.start() >= previous_start:
            continue
        previous_start = tail.rfind(b"\n", 0, candidate.start()) + 1
        end = tail.find(b"\n", candidate.end())
        record = tail[previous_start:end]
        try:
            event = json.loads(record)
        except (ValueError, RecursionError):
            continue
        if not isinstance(event, dict) or event.get("type") != "event_msg":
            continue
        payload = event.get("payload")
        if not isinstance(payload, dict):
            continue
        kind = payload.get("type")
        if not isinstance(kind, str) or kind not in LIFECYCLE:
            continue
        if payload.get("root_turn_id") not in (None, payload.get("turn_id")):
            continue
        timestamp = event.get("timestamp")
        observed = None
        if isinstance(timestamp, str):
            try:
                instant = datetime.fromisoformat(timestamp)
                if instant.tzinfo is not None:
                    observed = instant.timestamp()
            except (ValueError, OverflowError, OSError):
                pass
        return CodexLifecycle(LIFECYCLE[kind], observed)
    return None


def resumed_codex_state(tracked):
    if tracked is None:
        return None
    thread, home = tracked
    path = rollout_path(home, thread)
    if path:
        try:
            attributes = path.stat()
            if stat.S_ISREG(attributes.st_mode) and attributes.st_uid == os.getuid():
                lifecycle = reader_for(path).read(path)
                if lifecycle and (lifecycle.state != "running" or time.time() - attributes.st_mtime < ACTIVE_FRESHNESS):
                    return lifecycle
        except OSError:
            pass
    return CodexLifecycle("unavailable")
