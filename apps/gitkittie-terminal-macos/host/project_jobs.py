"""Authorize and track delegated jobs for locally available Git repositories."""

import asyncio
import base64
import hashlib
import json
import os
import re
import stat
import sys
from dataclasses import dataclass
from pathlib import Path
from uuid import UUID

from aiohttp import web

from job_worker import publish
import job_sandbox
from new_sessions import PROJECT_ID
import tmux_arguments

SHA = re.compile(r"(?:[0-9a-f]{40}|[0-9a-f]{64})")
MAX_PATCH = 2 * 1024 * 1024
MAX_TASK = 8 * 1024
JOB_PREFIX = "gitkittie-job-"


@dataclass(frozen=True)
class JobProfile:
    command: tuple[str, ...]
    trusted_revision: str
    allow_snapshot: bool
    isolation: str = "trusted"
    kind: str = "command"
    read_only_files: tuple[str, ...] = ()


def load_job_profiles(path, projects):
    config = json.loads(path.read_text())
    profiles = {}
    if not isinstance(config, dict):
        raise ValueError("Job profiles must be a JSON object.")
    for project_id, definitions in config.items():
        if project_id not in projects or not isinstance(definitions, dict):
            raise ValueError("Every job profile needs a configured project.")
        for name, definition in definitions.items():
            if not PROJECT_ID.fullmatch(name) or not isinstance(definition, dict):
                raise ValueError("Invalid job profile name or definition.")
            command = definition.get("command")
            trusted = definition.get("trusted_revision")
            snapshot = definition.get("allow_snapshot", False)
            isolation = definition.get("isolation", "trusted")
            kind = definition.get("kind", "command")
            if (not isinstance(command, list) or not command or not all(isinstance(arg, str) and "\0" not in arg for arg in command)
                    or not Path(command[0]).is_absolute() or not os.access(command[0], os.X_OK)
                    or not isinstance(trusted, str) or not SHA.fullmatch(trusted) or type(snapshot) is not bool):
                raise ValueError(f"Profile {name} requires executable arguments and a full trusted commit ID.")
            if isolation not in ("trusted", "offline") or kind not in ("command", "agent"):
                raise ValueError(f"Invalid job kind or isolation for {name}.")
            if kind == "agent" and isolation != "offline":
                raise ValueError(f"Agent profile {name} requires offline isolation.")
            if isolation == "offline" and not job_sandbox.available():
                raise ValueError(f"Profile {name} requires an offline job sandbox on this host.")
            files = definition.get("read_only_files", [])
            if not isinstance(files, list) or len(files) > 32 or (files and isolation != "offline"):
                raise ValueError(f"Profile {name} can grant up to 32 files to an offline job.")
            if not all(job_sandbox.is_approved_file(path) for path in files):
                raise ValueError(f"Profile {name} needs absolute, canonical paths to regular read-only files.")
            profiles[(project_id, name)] = JobProfile(tuple(command), trusted, snapshot, isolation, kind, tuple(files))
    return profiles


class ProjectJobs:
    def __init__(self, tmux, projects, profiles, db, root):
        root = root.absolute()
        self.tmux = tmux
        self.projects = projects
        self.profiles = profiles
        self.db = db
        self.root = root
        self.pending = {}
        if (any(profile.isolation == "offline" for profile in profiles.values())
                and job_sandbox.in_readable_runtime(root)):
            raise ValueError("Offline jobs need private state outside the system tool directories.")
        for (project_id, _), profile in profiles.items():
            if profile.isolation == "offline" and job_sandbox.in_readable_runtime(projects[project_id].directory):
                raise ValueError(f"Offline project {project_id} needs its checkout outside the system tool directories.")
            for file in map(Path, profile.read_only_files):
                if file.is_relative_to(root.resolve()) or any(
                    file.is_relative_to(project.directory) for project in projects.values()
                ):
                    raise ValueError("Offline profile files must be outside job state and project checkouts.")
        root.mkdir(mode=0o700, exist_ok=True)
        mode = root.lstat()
        if not stat.S_ISDIR(mode.st_mode) or mode.st_uid != os.getuid() or mode.st_mode & 0o077:
            raise ValueError("The job state directory must be private and owned by the host user.")
        with db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS jobs (
                    id TEXT PRIMARY KEY, owner TEXT NOT NULL, request TEXT NOT NULL
                )
            """)

    async def close(self):
        await asyncio.gather(*self.pending.values(), return_exceptions=True)

    async def recover(self, devices):
        by_name = {device.name: device for device in devices}
        rows = self.db.execute("SELECT id, owner, request FROM jobs").fetchall()
        for identity, owner, encoded in rows:
            device = by_name.get(owner)
            request = json.loads(encoded)
            grant = f"{request['project']}/{request['profile']}"
            if device and grant in device.jobs and (request["project"], request["profile"]) in self.profiles:
                self.schedule(identity)

    def schedule(self, identity):
        state = self.root / identity
        if (identity not in self.pending and not (state / "started").exists()
                and not (state / "result.json").exists()):
            self.pending[identity] = asyncio.create_task(self.launch(identity, state))

    @staticmethod
    def identity(value):
        try:
            return UUID(value).hex
        except (ValueError, AttributeError, TypeError):
            raise web.HTTPBadRequest(text="A valid job ID is required.")

    @staticmethod
    def name(identity):
        return f"{JOB_PREFIX}{identity}"

    def visible(self, device, backend_name):
        if not backend_name.startswith(JOB_PREFIX):
            return True
        key = backend_name.removeprefix(JOB_PREFIX)
        row = self.db.execute("SELECT owner, request FROM jobs WHERE id = ?", (key,)).fetchone()
        if not row:
            return False
        return self.can_read(device, row[0], json.loads(row[1]))

    @staticmethod
    def grant(request):
        return f"{request['project']}/{request['profile']}"

    def can_read(self, device, owner, request):
        grant = self.grant(request)
        return (device.name == owner and grant in device.jobs) or grant in device.observe_jobs

    def available(self, device):
        return [{"project": project, "profile": profile, "allows_snapshot": details.allow_snapshot,
                 "isolation": details.isolation, "kind": details.kind}
                for (project, profile), details in sorted(self.profiles.items())
                if f"{project}/{profile}" in device.jobs]

    async def submit(self, device, payload):
        if not isinstance(payload, dict):
            raise web.HTTPBadRequest(text="Invalid job request.")
        identity = self.identity(payload.get("request_id"))
        project_id, profile_id = payload.get("project"), payload.get("profile")
        if not isinstance(project_id, str) or not isinstance(profile_id, str):
            raise web.HTTPBadRequest(text="A configured project and profile are required.")
        profile = self.profiles.get((project_id, profile_id))
        if profile is None or f"{project_id}/{profile_id}" not in device.jobs:
            raise web.HTTPForbidden(text="This device cannot run that project profile.")
        project = self.projects[project_id]
        revision, parent = payload.get("revision"), payload.get("parent")
        if (not isinstance(revision, str) or not SHA.fullmatch(revision) or not isinstance(parent, str)
                or not parent or len(parent) > 240 or not parent.isprintable()):
            raise web.HTTPBadRequest(text="A full commit ID and parent session reference are required.")
        task, task_digest = None, None
        if (text := payload.get("task")) is not None:
            if profile.kind != "agent":
                raise web.HTTPBadRequest(text="Only agent profiles accept task instructions.")
            if not isinstance(text, str) or not text.strip() or "\0" in text:
                raise web.HTTPBadRequest(text="Task instructions must be nonempty UTF-8 text.")
            try:
                task = text.encode("utf-8")
            except UnicodeEncodeError as error:
                raise web.HTTPBadRequest(text="Task instructions must be valid UTF-8 text.") from error
            if len(task) > MAX_TASK:
                raise web.HTTPBadRequest(text="Task instructions must be at most 8 KiB.")
            task_digest = hashlib.sha256(task).hexdigest()
        patch, digest = None, None
        if payload.get("snapshot") is not None:
            if not profile.allow_snapshot:
                raise web.HTTPForbidden(text="This profile requires a committed revision.")
            try:
                patch = base64.b64decode(payload["snapshot"], validate=True)
            except (ValueError, TypeError):
                raise web.HTTPBadRequest(text="The snapshot must be a base64-encoded Git patch.")
            if not patch or len(patch) > MAX_PATCH:
                raise web.HTTPBadRequest(text="The snapshot must be a nonempty patch of at most 2 MiB.")
            digest = hashlib.sha256(patch).hexdigest()
            if digest != payload.get("snapshot_sha256"):
                raise web.HTTPBadRequest(text="The snapshot digest does not match its contents.")
        request = {"project": project_id, "profile": profile_id, "revision": revision, "parent": parent,
                   "kind": profile.kind, "isolation": profile.isolation,
                   "snapshot_digest": digest, "task_digest": task_digest}
        encoded = json.dumps(request, sort_keys=True)
        state = self.root / identity
        row = self.db.execute("SELECT owner, request FROM jobs WHERE id = ?", (identity,)).fetchone()
        if row is not None:
            previous = {"kind": "command", "isolation": "trusted", "task_digest": None, **json.loads(row[1])}
            if row[0] != device.name or previous != request:
                raise web.HTTPConflict(text="This job ID is already in use.")
        if row is None:
            if state.exists():
                raise web.HTTPConflict(text="This job directory already exists.")
            if not project.directory.is_dir() or project.directory.resolve() != project.directory:
                raise web.HTTPConflict(text="The configured project repository is unavailable.")
            state.mkdir(mode=0o700, exist_ok=False)
            if patch is not None:
                (state / "snapshot.patch").write_bytes(patch)
            if task is not None:
                (state / "task.txt").write_bytes(task)
            intent = {**request, "socket": project.socket, "repository": str(project.directory), "command": profile.command,
                      "trusted_revision": profile.trusted_revision, "read_only_files": profile.read_only_files,
                      "path": os.defpath + ":/opt/homebrew/bin:/usr/local/bin"}
            publish(state / "intent.json", intent)
            with self.db:
                self.db.execute("INSERT INTO jobs(id, owner, request) VALUES (?, ?, ?)", (identity, device.name, encoded))
        self.schedule(identity)
        return await self.describe(identity, request, True)

    async def launch(self, identity, state):
        try:
            intent = json.loads((state / "intent.json").read_text())
            socket = intent["socket"]
            if await self.session(identity, socket):
                return
            if (state / "cancel").exists():
                publish(state / "result.json", {"state": "cancelled", "exit_status": None})
                return
            project = self.projects.get(intent["project"])
            profile = self.profiles.get((intent["project"], intent["profile"]))
            if (not project or not profile or (project.socket, str(project.directory)) != (socket, intent["repository"])
                    or list(profile.command) != intent["command"] or profile.trusted_revision != intent["trusted_revision"]
                    or (profile.kind, profile.isolation) != (intent.get("kind", "command"), intent.get("isolation", "trusted"))
                    or profile.read_only_files != tuple(intent.get("read_only_files", ()))
                    or (intent["snapshot_digest"] and not profile.allow_snapshot)):
                publish(state / "result.json", {"state": "failed", "message": "The approved profile changed before launch."})
                return
            name = self.name(identity)
            worker = Path(__file__).with_name("job_worker.py").resolve()
            status, _, _ = await self.tmux.run(
                socket, "new-session", "-d", "-s", name, "-c", tmux_arguments.directory(str(state)),
                sys.executable, str(worker), str(state),
                ";", "set-option", "-t", name, "@gitkittie_label", f"Job · {intent['profile']}",
                ";", "set-option", "-t", name, "@gitkittie_project", intent["project"],
                ";", "set-option", "-w", "-t", f"{name}:", "remain-on-exit", "on", allow_start=True)
            if status and not (state / "started").exists() and not await self.session(identity, socket):
                publish(state / "result.json", {"state": "failed", "message": "The host could not start the job terminal."})
        except (OSError, web.HTTPException):
            if not (state / "started").exists():
                # A timeout can hide an accepted tmux launch. Keep this request
                # queued and recover it by ID on resubmission.
                return
        finally:
            self.pending.pop(identity, None)

    async def session(self, identity, socket):
        name = self.name(identity)
        return next((item for item in await self.tmux.sessions(socket) if item.backend_name == name), None)

    def lookup(self, device, identity, *, require_owner=False):
        key = self.identity(identity)
        row = self.db.execute("SELECT owner, request FROM jobs WHERE id = ?", (key,)).fetchone()
        if row is None:
            raise web.HTTPNotFound(text="No job for this device has that ID.")
        owner, encoded = row
        request = json.loads(encoded)
        if not self.can_read(device, owner, request):
            raise web.HTTPNotFound(text="No job for this device has that ID.")
        can_cancel = device.name == owner and self.grant(request) in device.jobs
        if require_owner and not can_cancel:
            raise web.HTTPForbidden(text="This device can only view the job.")
        return key, request, can_cancel

    async def describe(self, identity, request, can_cancel):
        state = self.root / identity
        intent = json.loads((state / "intent.json").read_text())
        result = state / "result.json"
        outcome = {"state": "running" if (state / "running.json").exists() else "queued"}
        terminal_error = None
        try:
            session = await self.session(identity, intent["socket"])
            if session is not None and not result.exists():
                code, output, _ = await self.tmux.run(session.socket, "list-panes", "-s", "-t", session.id,
                                                      "-F", "#{pane_dead}")
                if code:
                    terminal_error = "The host could not verify the job terminal."
                elif set(output.splitlines()) == {b"1"}:
                    outcome = {"state": "failed", "message": "The job process exited before recording an outcome."}
        except web.HTTPException as error:
            session = None
            terminal_error = error.text
        # A worker can publish its result while tmux is being queried. A
        # persisted outcome always takes precedence over terminal observation.
        if result.exists():
            outcome = json.loads(result.read_text())
        elif terminal_error is None and session is None and (state / "started").exists():
            outcome = {"state": "failed", "message": "The job terminal disappeared before recording an outcome."}
        summary = {key: value for key, value in request.items() if key != "task_digest"}
        return {"id": identity, **summary, **outcome,
                "terminal_error": terminal_error, "cancel_requested": (state / "cancel").exists(),
                "can_cancel": can_cancel,
                "session": {"socket": session.socket, "id": session.id, "generation": session.generation} if session else None}

    async def inspect(self, device, identity):
        key, request, can_cancel = self.lookup(device, identity)
        return await self.describe(key, request, can_cancel)

    async def cancel(self, device, identity):
        key, request, _ = self.lookup(device, identity, require_owner=True)
        state = self.root / key
        if not (state / "result.json").exists():
            (state / "cancel").touch(mode=0o600)
            if key not in self.pending and not (state / "started").exists():
                publish(state / "result.json", {"state": "cancelled", "exit_status": None})
        return await self.describe(key, request, True)

    def artifact(self, device, identity):
        key, _, _ = self.lookup(device, identity)
        state = self.root / key
        result = state / "result.json"
        patch = state / "changes.patch"
        if not result.exists() or json.loads(result.read_text()).get("artifact") is None or not patch.is_file():
            raise web.HTTPNotFound(text="This job has no patch.")
        return patch.read_bytes()
