"""Pane-scoped shell restart and retry reconciliation for tmux."""

import asyncio
import fcntl
import json
import os
import re
import signal
import sqlite3
import stat
import time
from dataclasses import asdict, dataclass
from pathlib import Path
from uuid import UUID

from aiohttp import web
import tmux_arguments

PANE = re.compile(r"%[0-9]+")
RETENTION_MARKER = "@gitkittie_restart"
PANE_FORMAT = "\t".join((
    "#{pane_id}", "#{pane_pid}", "#{pane_dead}", "#{pane_index}", "#{pane_dead_status}", "#{pane_dead_time}",
    "#{s/[\x01-\x1f\x7f]/ /g:window_name}", "#{s/[\x01-\x1f\x7f]/ /g:pane_current_command}",
    "#{?pane_dead,#{pane_start_path},#{pane_current_path}}",
))


@dataclass(frozen=True)
class Pane:
    id: str
    pid: int
    exited: bool
    index: int
    exit_status: int | None
    exited_at: str
    window: str
    program: str
    directory: str


@dataclass(frozen=True)
class Restart:
    socket: str
    session: str
    generation: str
    pane: str
    pid: int
    exited_at: str
    directory: str
    shell: str
    program: str
    force_after: str | None

    @property
    def session_key(self):
        return self.socket, self.session, self.generation


LOCK_WAIT_SECONDS = 15


class PaneRestarts:
    def __init__(self, tmux, database: Path, *, grace_seconds=3, lock_wait=LOCK_WAIT_SECONDS):
        self.tmux = tmux
        self.grace_seconds = grace_seconds
        self.jobs = {}
        self.active_sessions = set()
        lockfile = database.with_name(database.name + ".lock")
        fd = os.open(lockfile, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            self.validate_private(fd)
            self.acquire(fd, lock_wait)
            db_fd = os.open(database, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            try:
                self.validate_private(db_fd)
            finally:
                os.close(db_fd)
            self.db = sqlite3.connect(database)
        except BaseException:
            os.close(fd)
            raise
        self.lock_fd = fd
        # Write-ahead logging keeps its log open instead of creating a rollback journal for every write. With the
        # default, a host short of file descriptors failed its inventory writes with "unable to open database file"
        # (GITKITTIE-213); with it, a write needs no new descriptor.
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.execute("""
            CREATE TABLE IF NOT EXISTS restarts (
                id TEXT PRIMARY KEY, owner TEXT NOT NULL, target TEXT NOT NULL,
                result TEXT
            )
        """)
        self.db.execute("CREATE TABLE IF NOT EXISTS retention (id TEXT PRIMARY KEY, original TEXT NOT NULL)")
        self.db.commit()

    @staticmethod
    def acquire(fd, wait):
        """Take the restart lock. One host holds it at a time; a host that is starting while the
        previous one is still shutting down (it awaits its restart jobs first) waits for it, up to
        `wait` seconds, instead of failing at once with EAGAIN (GITKITTIE-206)."""
        deadline = time.monotonic() + wait
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise RuntimeError("Another Terminal host is still running on this state folder.") from None
                time.sleep(0.1)

    @staticmethod
    def validate_private(fd):
        attributes = os.fstat(fd)
        if not stat.S_ISREG(attributes.st_mode) or attributes.st_uid != os.getuid() or attributes.st_mode & 0o077:
            raise ValueError("Restart state files must be private and owned by the host user.")

    async def close(self):
        await asyncio.gather(*self.jobs.values())
        self.db.close()
        os.close(self.lock_fd)

    async def command(self, socket, *arguments):
        code, out, _ = await self.tmux.run(socket, *arguments)
        if code:
            raise web.HTTPConflict(text=f"tmux could not {arguments[0].replace('-', ' ')}.")
        return out.decode("utf-8", errors="replace").removesuffix("\n")

    async def panes(self, socket, session):
        # The working directory is queried separately so newlines in a path
        # cannot be mistaken for a pane record.
        output = await self.command(socket, "list-panes", "-s", "-t", session, "-F",
                                    PANE_FORMAT.rsplit("\t", 1)[0])
        return [self.parse_pane(line, directory=False) for line in output.split("\n") if line]

    @staticmethod
    def parse_pane(value, *, directory):
        parts = value.split("\t", 8)
        if len(parts) != (9 if directory else 8):
            raise web.HTTPServiceUnavailable(text="tmux returned incomplete pane details.")
        identity, pid, dead, index, exit_status, exited_at, window, program = parts[:8]
        if (not PANE.fullmatch(identity) or not index.isdecimal() or dead not in ("0", "1")
                or (dead == "0" and not pid.isdecimal())):
            raise web.HTTPServiceUnavailable(text="tmux returned invalid pane details.")
        return Pane(identity, int(pid or "0"), dead == "1", int(index),
                    int(exit_status) if exit_status.isdecimal() else None, exited_at,
                    window, program, parts[8] if directory else "")

    async def shell(self, socket, session):
        return await self.command(socket, "show-options", "-Av", "-t", session, "default-shell")

    async def details(self, socket, pane):
        details = await self.command(socket, "display-message", "-p", "-t", pane, PANE_FORMAT)
        return self.parse_pane(details, directory=True)

    async def list_panes(self, target):
        panes = await self.panes(target.socket, target.id)
        details = await asyncio.gather(*(self.details(target.socket, pane.id) for pane in panes))
        return {"panes": [asdict(pane) for pane in details], "shell": await self.shell(target.socket, target.id)}

    @staticmethod
    def identity(value):
        try:
            return str(UUID(value))
        except (ValueError, TypeError, AttributeError):
            raise web.HTTPBadRequest(text="A valid restart request ID is required.")

    async def request(self, owner, data):
        if not isinstance(data, dict):
            raise web.HTTPBadRequest(text="Invalid restart request.")
        key = self.identity(data.get("request_id"))
        force = data.get("force_after")
        if force is not None:
            force = self.identity(force)
        fields = ("socket", "session", "generation", "pane", "directory", "shell", "exited_at", "program")
        if (not all(isinstance(data.get(field), str) for field in fields) or
                not PANE.fullmatch(data["pane"]) or type(data.get("pid")) is not int
                or (data["pid"] <= 1 and not (data["pid"] == 0 and data["exited_at"].isdecimal()))):
            raise web.HTTPBadRequest(text="Invalid pane identity or launch details.")
        target = Restart(**{field: data[field] for field in fields}, pid=data["pid"], force_after=force)
        encoded = json.dumps(asdict(target), sort_keys=True)
        existing = self.db.execute("SELECT owner, target, result FROM restarts WHERE id = ?", (key,)).fetchone()
        if existing:
            if existing[:2] != (owner, encoded):
                raise web.HTTPConflict(text="This restart ID is already in use.")
            if key in self.jobs:
                return await asyncio.shield(self.jobs[key])
            if existing[2] is not None:
                await self.restore_retention(key, target)
                return json.loads(existing[2])
            return await self.reconcile(key, target)

        if self.active_sessions:
            raise web.HTTPConflict(text="A pane restart is already in progress on this host.")
        if force is not None:
            previous = self.db.execute("SELECT owner, target, result FROM restarts WHERE id = ?", (force,)).fetchone()
            original = {**asdict(target), "force_after": None}
            if (not previous or previous[:2] != (owner, json.dumps(original, sort_keys=True))
                    or not previous[2] or json.loads(previous[2])["state"] != "waiting"):
                raise web.HTTPConflict(text="Force restart requires a matching graceful attempt that timed out.")

        with self.db:
            self.db.execute("INSERT INTO restarts(id, owner, target) VALUES (?, ?, ?)", (key, owner, encoded))
        self.active_sessions.add(target.session_key)
        task = asyncio.create_task(self.execute(key, target))
        self.jobs[key] = task
        return await asyncio.shield(task)

    async def status(self, owner, request_id):
        key = self.identity(request_id)
        row = self.db.execute("SELECT target, result FROM restarts WHERE id = ? AND owner = ?",
                              (key, owner)).fetchone()
        if row is None:
            return {"request_id": key, "state": "unrecorded", "message": "This device has no recorded restart for that ID."}
        encoded, result = row
        if result is not None:
            if key not in self.jobs:
                await self.restore_retention(key, Restart(**json.loads(encoded)))
            return json.loads(result)
        if key in self.jobs:
            return {"request_id": key, "state": "running", "message": "The host is restarting this pane."}
        return await self.reconcile(key, Restart(**json.loads(encoded)))

    def record(self, key, state, message, **details):
        result = {"request_id": key, "state": state, "message": message, **details}
        with self.db:
            self.db.execute("UPDATE restarts SET result = ? WHERE id = ?", (json.dumps(result), key))
        return result

    async def reconcile(self, key, target):
        try:
            pane = await self.checked_pane(target, check_pid=False)
            await self.restore_retention(key, target)
        except web.HTTPException:
            return self.record(key, "interrupted", "Host restarted before recording an outcome. The pane could not be verified.")
        return self.record(key, "interrupted", "Host restarted before recording an outcome. Review the current pane before trying again.",
                           pid=pane.pid, exited=pane.exited)

    async def checked_pane(self, target, *, check_pid=True, allow_exit=False):
        session = await self.tmux.resolve(*target.session_key)
        if session.kind == "login" or session.backend_name.startswith("gitkittie-job-"):
            raise web.HTTPForbidden(text="This session has its own lifecycle.")
        panes = await self.panes(target.socket, target.session)
        if not any(pane.id == target.pane for pane in panes):
            raise web.HTTPConflict(text="The selected pane is no longer in this session.")
        pane = await self.details(target.socket, target.pane)
        if check_pid and (pane.pid, pane.exited_at) != (target.pid, target.exited_at) and not (allow_exit and pane.exited):
            raise web.HTTPConflict(text="A different process is now running in this pane.")
        return pane

    async def execute(self, key, target):
        try:
            return await self.restart(key, target)
        except web.HTTPException as error:
            return self.failure(key, error.text)
        except OSError:
            return self.failure(key, "The host could not stop or relaunch the selected pane.")
        finally:
            self.active_sessions.discard(target.session_key)
            self.jobs.pop(key, None)

    def failure(self, key, message):
        row = self.db.execute("SELECT result FROM restarts WHERE id = ?", (key,)).fetchone()
        if row[0] is not None:
            result = json.loads(row[0])
            result["message"] += " The host could not restore the pane's original exit setting."
            with self.db:
                self.db.execute("UPDATE restarts SET result = ? WHERE id = ?", (json.dumps(result), key))
            return result
        return self.record(key, "failed", message)

    async def restart(self, key, target):
        pane = await self.checked_pane(target)
        shell = await self.shell(target.socket, target.session)
        if (shell != target.shell or pane.directory != target.directory or not Path(shell).is_absolute()
                or not os.access(shell, os.X_OK) or not Path(pane.directory).is_dir()):
            raise web.HTTPConflict(text="The working directory or shell changed. Review the new launch details.")
        socket, identity = target.socket, target.pane
        prior = self.db.execute("SELECT retention.id, restarts.target FROM retention JOIN restarts USING (id)").fetchall()
        for previous_id, encoded in prior:
            previous = Restart(**json.loads(encoded))
            if previous.session_key == target.session_key and previous.pane == identity:
                await self.restore_retention(previous_id, previous)
        original = await self.command(socket, "show-options", "-pqv", "-t", identity, "remain-on-exit")
        with self.db:
            self.db.execute("INSERT INTO retention(id, original) VALUES (?, ?)", (key, original))
        try:
            await self.command(socket, "set-option", "-p", "-t", identity, RETENTION_MARKER, key)
            await self.command(socket, "set-option", "-p", "-t", identity, "remain-on-exit", "on")
            stopped = await self.checked_pane(target)
            if not stopped.exited:
                if stopped.program != target.program or stopped.directory != target.directory:
                    raise web.HTTPConflict(text="The foreground program or working directory changed. Review the pane again.")
                try:
                    # A tmux pane's child starts its own process group.
                    if os.getpgid(stopped.pid) != stopped.pid:
                        raise web.HTTPConflict(text="The selected pane process could not be identified safely.")
                    os.kill(stopped.pid, signal.SIGKILL if target.force_after else signal.SIGHUP)
                except ProcessLookupError:
                    pass
                deadline = asyncio.get_running_loop().time() + self.grace_seconds
                while not stopped.exited and asyncio.get_running_loop().time() < deadline:
                    await asyncio.sleep(.08)
                    stopped = await self.checked_pane(target, allow_exit=True)
            if not stopped.exited:
                if target.force_after:
                    return self.record(key, "failed", "The pane still has a running process after the force request.")
                return self.record(key, "waiting", "The pane is still running. You can leave it open or confirm a force restart.")

            # Refuse to kill a process that may have been launched since our check.
            directory = tmux_arguments.directory(pane.directory)
            await self.command(socket, "respawn-pane", "-t", identity, "-c", directory, shell, "-l")
            await asyncio.sleep(.25)
            launched = await self.checked_pane(target, check_pid=False)
            if launched.exited or launched.pid == target.pid:
                raise web.HTTPConflict(text="The new shell did not stay running.")
            return self.record(key, "restarted", "A new shell is running in the selected pane.",
                               pid=launched.pid, previous_pid=target.pid, exit_status=stopped.exit_status)
        finally:
            await self.restore_retention(key, target)

    async def restore_retention(self, key, target):
        row = self.db.execute("SELECT original FROM retention WHERE id = ?", (key,)).fetchone()
        if row is None:
            return
        socket, identity = target.socket, target.pane
        try:
            await self.tmux.resolve(*target.session_key)
            marker = await self.command(socket, "show-options", "-pqv", "-t", identity, RETENTION_MARKER)
        except web.HTTPConflict:
            marker = None
        if marker == key:
            pane = await self.details(socket, identity)
            setting = await self.command(socket, "show-options", "-pqv", "-t", identity, "remain-on-exit")
            if not pane.exited and setting == "on":
                original = row[0]
                if original:
                    await self.command(socket, "set-option", "-p", "-t", identity, "remain-on-exit", original)
                else:
                    await self.command(socket, "set-option", "-pu", "-t", identity, "remain-on-exit")
            await self.command(socket, "set-option", "-pu", "-t", identity, RETENTION_MARKER)
        with self.db:
            self.db.execute("DELETE FROM retention WHERE id = ?", (key,))
