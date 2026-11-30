"""Launch persistent tmux shells in authorized locations."""

import asyncio
import json
import os
import re
import shutil
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from uuid import UUID

from aiohttp import web
import tmux_arguments

PROJECT_ID = re.compile(r"[a-zA-Z0-9_-]{1,64}")
HOME_DESTINATION = "@home"
LOGIN_PREFIX = "gitkittie-login-"
LOGIN_COMMANDS = {
    "claude": ("claude", "auth", "login"),
    "codex": ("codex", "login", "--device-auth"),
    "gh": ("gh", "auth", "login", "--web", "--git-protocol", "https"),
}
LOGIN_SCRIPT = """
export PATH="$1"
shift
BROWSER=/usr/bin/false GH_PROMPT_DISABLED=1 "$@"
status=$?
if [ "$status" -eq 0 ]; then
    printf '\\nSign-in finished. Press Enter to close.\\n'
else
    printf '\\nSign-in exited (%s). Press Enter to close.\\n' "$status"
fi
read -r ignored
exit "$status"
"""


def login_command(tool):
    command, *arguments = LOGIN_COMMANDS[tool]
    home = Path.home()
    nvm = sorted((home / ".nvm/versions/node").glob("v[0-9]*.*/bin"),
                 key=lambda folder: tuple(int(part) for part in re.findall(r"\d+", folder.parent.name)), reverse=True)
    directories = [os.environ.get("NVM_BIN"), str(home / ".local/bin"), *map(str, nvm), str(home / ".bun/bin"),
                   os.environ.get("PATH", os.defpath), "/opt/homebrew/bin", "/usr/local/bin"]
    path = os.pathsep.join(directory for directory in directories if directory)
    executable = shutil.which(command, path=path)
    return ["/bin/sh", "-c", LOGIN_SCRIPT, "login", path, executable, *arguments] if executable else None


@dataclass(frozen=True)
class Project:
    name: str
    directory: Path
    socket: str


def load_projects(path: Path, sockets: dict[str, str | None]) -> dict[str, Project]:
    raw = json.loads(path.read_text())
    if not isinstance(raw, dict):
        raise ValueError("Projects must be a JSON object.")
    projects = {}
    for identity, config in raw.items():
        if not PROJECT_ID.fullmatch(identity) or not isinstance(config, dict):
            raise ValueError("Invalid project ID or configuration.")
        name = config.get("name", identity)
        directory = config.get("directory")
        socket = config.get("socket", "default")
        if (not isinstance(name, str) or not name.strip() or not name.strip().isprintable() or not isinstance(directory, str)
                or not Path(directory).is_absolute() or not isinstance(socket, str) or socket not in sockets):
            raise ValueError(f"Project {identity} needs a name, an absolute directory and a configured tmux socket.")
        projects[identity] = Project(name.strip(), Path(directory).resolve(), socket)
    return projects


class NewSessions:
    def __init__(self, tmux, projects, db):
        self.tmux = tmux
        self.projects = dict(projects)
        if tmux.sockets:
            self.projects[HOME_DESTINATION] = Project("Home Folder", Path.home().resolve(), next(iter(tmux.sockets)))
        self.db = db
        self.pending = {}
        with db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS new_sessions (
                    id TEXT PRIMARY KEY, owner TEXT NOT NULL, project TEXT NOT NULL,
                    socket TEXT NOT NULL, label TEXT NOT NULL, result TEXT, replaces TEXT
                )
            """)
            columns = {column[1] for column in db.execute("PRAGMA table_info(new_sessions)")}
            if "replaces" not in columns:
                db.execute("ALTER TABLE new_sessions ADD COLUMN replaces TEXT")
            if "login" not in columns:
                db.execute("ALTER TABLE new_sessions ADD COLUMN login TEXT")
            if "launch_directory" not in columns:
                db.execute("ALTER TABLE new_sessions ADD COLUMN launch_directory TEXT")
            if "display_label" not in columns:
                db.execute("ALTER TABLE new_sessions ADD COLUMN display_label TEXT")
            db.execute("CREATE INDEX IF NOT EXISTS session_replacement ON new_sessions(replaces)")

    async def close(self):
        await asyncio.gather(*self.pending.values(), return_exceptions=True)

    async def reconcile_replacements(self):
        rows = self.db.execute("""
            SELECT id, socket, project, label FROM new_sessions
            WHERE replaces IS NOT NULL AND result IS NULL
        """).fetchall()
        for identity, socket, project_id, title in rows:
            project = self.projects.get(project_id)
            if project is None or project.socket != socket:
                continue
            try:
                await self.recover(identity, socket, project_id, title)
            except web.HTTPConflict:
                self.record(identity, "interrupted", message="The replacement shell ended during recovery.")
            except web.HTTPServiceUnavailable:
                # The same request can still be retried when tmux responds.
                continue

    def list_projects(self, allowed):
        return [{"id": identity, "name": project.name, "directory": str(project.directory)}
                for identity, project in sorted(self.projects.items()) if identity in allowed]

    def login_tools(self, device):
        if not device.control or HOME_DESTINATION not in device.session_destinations or HOME_DESTINATION not in self.projects:
            return []
        return [tool for tool in LOGIN_COMMANDS if login_command(tool)]

    def may_view_login(self, device, backend_name):
        identity = backend_name.removeprefix(LOGIN_PREFIX)
        return self.db.execute("SELECT 1 FROM new_sessions WHERE id = ? AND owner = ? AND login IS NOT NULL",
                               (identity, device.name)).fetchone() is not None

    def destination(self, device, project_id):
        if not isinstance(project_id, str) or project_id not in device.session_destinations or project_id not in self.projects:
            raise web.HTTPForbidden(text="This device cannot start a session in that location.")
        return self.projects[project_id]

    def folder(self, device, project_id, path):
        project = self.destination(device, project_id)
        if path is None:
            return project.directory
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot choose a starting folder.")
        if not isinstance(path, str) or len(path) > 4096 or "\x00" in path or not Path(path).is_absolute():
            raise web.HTTPBadRequest(text="Enter an absolute folder path on this host.")
        try:
            folder = Path(path).resolve()
        except (OSError, RuntimeError, ValueError):
            raise web.HTTPConflict(text="That folder could not be resolved on the host.") from None
        if project_id != HOME_DESTINATION and not folder.is_relative_to(project.directory):
            raise web.HTTPForbidden(text="Choose a folder inside the selected project.")
        return folder

    async def folders(self, device, project_id, path):
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot browse folders.")
        current = self.folder(device, project_id, path)
        root = Path(current.anchor) if project_id == HOME_DESTINATION else self.projects[project_id].directory

        def children():
            try:
                return sorted((entry.name for entry in current.iterdir() if not entry.name.startswith(".")
                               and entry.is_dir() and (project_id == HOME_DESTINATION
                                                       or entry.resolve().is_relative_to(root))), key=str.casefold)
            except (OSError, RuntimeError, ValueError):
                raise web.HTTPConflict(text="That folder could not be opened on the host.") from None

        entries = await asyncio.to_thread(children)
        return {"path": str(current), "parent": str(current.parent) if current != root else None,
                "folders": entries[:500], "truncated": len(entries) > 500}

    def recoverable(self, allowed, active):
        if not allowed:
            return []
        rows = self.db.execute("""
            SELECT original.id, original.project, original.socket, COALESCE(original.display_label, original.label), original.launch_directory FROM new_sessions original
            WHERE original.login IS NULL AND json_extract(original.result, '$.state') = 'created' AND NOT EXISTS (
                SELECT 1 FROM new_sessions replacement WHERE replacement.replaces = original.id
                AND (replacement.result IS NULL OR json_extract(replacement.result, '$.state') = 'created')
            ) ORDER BY original.rowid DESC
        """)
        result = []
        for identity, project_id, socket, title, folder in rows:
            project = self.projects.get(project_id)
            if (project_id in allowed and project and project.socket == socket and socket in active
                    and self.tmux_name(identity) not in active[socket]):
                item = {"id": identity, "project": project_id, "name": title}
                if folder is not None:
                    item["directory"] = folder
                result.append(item)
                if len(result) == 20:
                    break
        return result

    async def request(self, device, data):
        if not isinstance(data, dict):
            raise web.HTTPBadRequest(text="Invalid new session request.")
        try:
            identity = UUID(data["request_id"]).hex
            project_id = data["project"]
            title = data["title"].strip()
            replaces = UUID(data["replaces"]).hex if data.get("replaces") is not None else None
        except (KeyError, ValueError, TypeError, AttributeError):
            raise web.HTTPBadRequest(text="A request ID, location and session name are required.")
        project = self.destination(device, project_id)
        if not title or len(title) > 80 or not title.isprintable():
            raise web.HTTPBadRequest(text="Enter a printable session name of up to 80 characters.")
        login = data.get("login")
        requested_folder = data.get("directory")
        if login is not None:
            if (not isinstance(login, str) or login not in LOGIN_COMMANDS or replaces
                    or requested_folder is not None or project_id != HOME_DESTINATION):
                raise web.HTTPBadRequest(text="Choose a supported sign-in tool in the Home Folder.")
            if not device.control:
                raise web.HTTPForbidden(text="This device cannot start sign-in sessions.")
        if replaces:
            original = self.db.execute("SELECT launch_directory FROM new_sessions WHERE id = ?", (replaces,)).fetchone()
            if original:
                requested_folder = original[0]
        folder = self.folder(device, project_id, requested_folder)
        override = str(folder) if requested_folder is not None else None
        active = await self.tmux.sessions(project.socket) if replaces else ()
        recorded = self.db.execute(
            "SELECT owner, project, socket, label, replaces, login, launch_directory, result FROM new_sessions WHERE id = ?",
            (identity,)).fetchone()
        if recorded:
            if (device.name, project_id, project.socket, title, replaces, login, override) != recorded[:7]:
                raise web.HTTPConflict(text="This session request ID is already in use.")
            if identity in self.pending:
                return await asyncio.shield(self.pending[identity])
            if recorded[7] is not None:
                return json.loads(recorded[7])
            return await self.recover(identity, project.socket, project_id, title, login)

        if not folder.is_dir() or folder.resolve() != folder:
            raise web.HTTPConflict(text="The launch directory is unavailable on this host.")
        if replaces:
            self.authorize_replacement(replaces, project_id, project.socket, title, active)
        command = login_command(login) if login else []
        if command is None:
            raise web.HTTPConflict(text="This sign-in tool is not installed on the host.")
        with self.db:
            self.db.execute("""INSERT INTO new_sessions(id, owner, project, socket, label, replaces, login, launch_directory)
                               VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
                            (identity, device.name, project_id, project.socket, title, replaces, login, override))
        task = asyncio.create_task(self.launch(identity, project_id, replace(project, directory=folder), title, login, command))
        self.pending[identity] = task
        return await asyncio.shield(task)

    def authorize_replacement(self, identity, project, socket, label, active):
        original = self.db.execute("""
            SELECT project, socket, COALESCE(display_label, label) FROM new_sessions
            WHERE id = ? AND login IS NULL AND json_extract(result, '$.state') = 'created'
        """, (identity,)).fetchone()
        if original != (project, socket, label):
            raise web.HTTPNotFound(text="This managed session is unavailable for recovery.")
        if any(item.backend_name == self.tmux_name(identity) for item in active):
            raise web.HTTPConflict(text="The original shell is still running.")
        replacement = self.db.execute("""
            SELECT 1 FROM new_sessions WHERE replaces = ?
            AND (result IS NULL OR json_extract(result, '$.state') = 'created') LIMIT 1
        """, (identity,)).fetchone()
        if replacement:
            raise web.HTTPConflict(text="A replacement shell has already been requested.")

    async def launch(self, identity, project_id, project, title, login, command):
        try:
            name = self.tmux_name(identity, login)
            directory = tmux_arguments.directory(str(project.directory))
            code, _, _ = await self.tmux.run(
                project.socket, "new-session", "-d", "-s", name, "-c", directory, *command, allow_start=True)
            if code:
                return self.record(identity, "failed", message="The host could not start the shell.")
            return await self.recover(identity, project.socket, project_id, title, login)
        except (OSError, web.HTTPException):
            # Keep the incomplete record for reconciliation if tmux accepted
            # the launch but its acknowledgement was lost.
            raise web.HTTPServiceUnavailable(text="Could not verify the launch. Retry to check the same request.")
        finally:
            self.pending.pop(identity, None)

    def remember_name(self, backend_name, label):
        if re.fullmatch(r"gitkittie-[0-9a-f]{32}", backend_name):
            with self.db:
                self.db.execute("""
                    UPDATE new_sessions SET display_label = ?,
                        result = CASE WHEN json_extract(result, '$.state') = 'created'
                            THEN json_set(result, '$.session.name', ?) ELSE result END
                    WHERE id = ? AND login IS NULL
                """, (label, label, backend_name.removeprefix("gitkittie-")))

    async def recover(self, identity, socket, project_id, title, login=None):
        name = self.tmux_name(identity, login)
        session = next((item for item in await self.tmux.sessions(socket) if item.backend_name == name), None)
        if session is None:
            return self.record(identity, "interrupted", message="The requested shell is no longer available.")
        # One request owns this name. Update display options after launch so
        # inventory stays human-readable even across a daemon restart.
        record = self.db.execute("SELECT display_label FROM new_sessions WHERE id = ?", (identity,)).fetchone()
        if record and record[0]:
            title = record[0]
        code, _, _ = await self.tmux.run(socket, "set-option", "-t", session.id, "@gitkittie_label",
                                         tmux_arguments.literal(title),
                                         ";", "set-option", "-t", session.id, "@gitkittie_project", project_id,
                                         ";", "set-option", "-t", session.id, "@gitkittie_request", identity)
        if code:
            raise web.HTTPServiceUnavailable(text="The shell started but its display details could not be saved.")
        updated = await self.tmux.resolve(socket, session.id, session.generation)
        return self.record(identity, "created", session=asdict(updated))

    @staticmethod
    def tmux_name(identity, login=None):
        return f"{LOGIN_PREFIX}{identity}" if login else f"gitkittie-{identity}"

    def record(self, identity, state, **values):
        result = {"state": state, **values}
        with self.db:
            self.db.execute("UPDATE new_sessions SET result = ? WHERE id = ?", (json.dumps(result), identity))
        return result
