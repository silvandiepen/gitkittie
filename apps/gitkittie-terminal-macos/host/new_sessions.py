"""Launch persistent tmux shells in authorized locations."""

import asyncio
import json
import os
import re
import shutil
import time
from dataclasses import dataclass, replace
from pathlib import Path
from uuid import UUID

from aiohttp import web
import agent_launch
import tmux_arguments
from agent_setup import AgentSetup
from codex_runtime_activity import RESUME_ID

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


def tool_search_path():
    home = Path.home()
    nvm = sorted((home / ".nvm/versions/node").glob("v[0-9]*.*/bin"),
                 key=lambda folder: tuple(int(part) for part in re.findall(r"\d+", folder.parent.name)), reverse=True)
    directories = [os.environ.get("NVM_BIN"), str(home / ".local/bin"), *map(str, nvm), str(home / ".bun/bin"),
                   os.environ.get("PATH", os.defpath), "/opt/homebrew/bin", "/usr/local/bin"]
    return os.pathsep.join(directory for directory in directories if directory)


def login_command(tool):
    command, *arguments = LOGIN_COMMANDS[tool]
    path = tool_search_path()
    executable = shutil.which(command, path=path)
    return ["/bin/sh", "-c", LOGIN_SCRIPT, "login", path, executable, *arguments] if executable else None


CODEX_RESUME_SCRIPT = """
PATH="$1" CODEX_HOME="$2" "$3" resume "$4" --no-alt-screen
exec "$5" -l
"""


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
    def __init__(self, tmux, projects, db, boot_id=None, agent_instructions=None):
        self.tmux = tmux
        self.projects = dict(projects)
        if tmux.sockets:
            self.projects[HOME_DESTINATION] = Project("Home Folder", Path.home().resolve(), next(iter(tmux.sockets)))
        self.db = db
        self.boot_id = boot_id
        self.home = Path.home()
        self.agent_setup = AgentSetup(agent_instructions)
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
            if "last_live_boot" not in columns:
                db.execute("ALTER TABLE new_sessions ADD COLUMN last_live_boot TEXT")
            if "agent" not in columns:
                db.execute("ALTER TABLE new_sessions ADD COLUMN agent TEXT")
            for column, kind in (("last_used_at", "INTEGER"), ("codex_thread", "TEXT"),
                                 ("codex_home", "TEXT"), ("codex_observed_at", "INTEGER")):
                if column not in columns:
                    db.execute(f"ALTER TABLE new_sessions ADD COLUMN {column} {kind}")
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

    def agents(self, device):
        if not device.control or not device.session_destinations:
            return []
        return self.agent_setup.snapshot(tool_search_path(), self.home)[0]

    def agent_instructions(self, device):
        if not device.control or not device.session_destinations:
            return None
        return self.agent_setup.snapshot(tool_search_path(), self.home)[1]

    def set_up_agent(self, tool, account, action, tmux):
        agents, instructions = self.agent_setup.apply(tool, account, action, tool_search_path(), self.home, tmux)
        return {"agents": agents, "agent_instructions": instructions}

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

    def live_before_inventory(self):
        if self.boot_id is None:
            return {}
        return dict(self.db.execute("SELECT id, socket FROM new_sessions WHERE last_live_boot = ?",
                                    (self.boot_id,)))

    def remember_inventory(self, previous, active, observed_at):
        ended = [(identity, self.boot_id) for identity, socket in previous.items()
                 if socket in active and self.tmux_name(identity) not in active[socket]]
        live = [(self.boot_id, used_at, name.removeprefix("gitkittie-"), socket, self.boot_id, used_at)
                for socket, names in active.items() for name, (used_at, _) in names.items()
                if re.fullmatch(r"gitkittie-[0-9a-f]{32}", name)]
        with self.db:
            self.db.executemany("UPDATE new_sessions SET last_live_boot = NULL WHERE id = ? AND last_live_boot = ?", ended)
            self.db.executemany("""
                UPDATE new_sessions SET last_live_boot = ?, last_used_at = MAX(COALESCE(last_used_at, 0), COALESCE(?, 0))
                WHERE id = ? AND socket = ? AND last_live_boot IS NOT ''
                AND (last_live_boot IS NOT ? OR COALESCE(last_used_at, 0) < ?)
            """, live)

            for socket, names in active.items():
                for name, (_, conversation) in names.items():
                    if conversation and re.fullmatch(r"gitkittie-[0-9a-f]{32}", name):
                        self.remember_codex(socket, name, conversation, observed_at)

    def remember_codex(self, socket, backend_name, conversation, observed_at):
        thread, home = conversation
        self.db.execute("""
            UPDATE new_sessions SET codex_thread = ?, codex_home = ?, codex_observed_at = ?
            WHERE id = ? AND socket = ? AND last_live_boot IS NOT ''
            AND (codex_observed_at IS NULL OR codex_observed_at < ?)
        """, (thread, str(home), observed_at, backend_name.removeprefix("gitkittie-"), socket, observed_at))

    def remember_closed(self, session, observed_at):
        # An older inventory snapshot may still list the shell after a successful close.
        if re.fullmatch(r"gitkittie-[0-9a-f]{32}", session.backend_name):
            with self.db:
                if session.codex_conversation:
                    self.remember_codex(session.socket, session.backend_name, session.codex_conversation, observed_at)
                self.db.execute("""
                    UPDATE new_sessions SET last_live_boot = '',
                        last_used_at = MAX(COALESCE(last_used_at, 0), COALESCE(?, 0))
                    WHERE id = ? AND socket = ?
                """, (session.last_used_at, session.backend_name.removeprefix("gitkittie-"), session.socket))

    def recent_folders(self, device):
        if not device.control:
            return []
        rows = self.db.execute("""
            SELECT project, socket, launch_directory FROM new_sessions
            WHERE owner = ? AND login IS NULL AND json_extract(result, '$.state') = 'created'
            GROUP BY project, socket, launch_directory ORDER BY MAX(rowid) DESC
        """, (device.name,))
        result, seen = [], set()
        for project_id, socket, directory in rows:
            project = self.projects.get(project_id)
            if project_id not in device.session_destinations or not project or project.socket != socket:
                continue
            folder = directory or str(project.directory)
            key = project_id, folder
            if key not in seen:
                seen.add(key)
                result.append({"project": project_id, "directory": folder})
                if len(result) == 8:
                    break
        return result

    def recoverable(self, allowed, active):
        if not allowed:
            return []
        rows = self.db.execute("""
            SELECT original.id, original.project, original.socket, COALESCE(original.display_label, original.label), original.launch_directory, original.last_live_boot, original.last_used_at, original.codex_thread
            FROM new_sessions original
            WHERE original.login IS NULL AND json_extract(original.result, '$.state') = 'created' AND NOT EXISTS (
                SELECT 1 FROM new_sessions replacement WHERE replacement.replaces = original.id
                AND (replacement.result IS NULL OR json_extract(replacement.result, '$.state') = 'created')
            ) ORDER BY (COALESCE(original.last_live_boot, '') NOT IN ('', ?)) DESC, original.last_used_at DESC, original.rowid DESC
        """, (self.boot_id,))
        result = []
        for identity, project_id, socket, title, folder, last_live_boot, used_at, codex_thread in rows:
            project = self.projects.get(project_id)
            if (project_id in allowed and project and project.socket == socket and socket in active
                    and self.tmux_name(identity) not in active[socket]):
                item = {"id": identity, "project": project_id, "name": title}
                if self.boot_id and last_live_boot and last_live_boot != self.boot_id:
                    item["interrupted_by_reboot"] = True
                if codex_thread:
                    item["resumes_codex"] = True
                if used_at:
                    item["last_used_at"] = used_at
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
        agent, command = None, []
        if data.get("agent") is not None:
            if login is not None or replaces:
                raise web.HTTPBadRequest(text="An agent can only start in a new session.")
            if not device.control:
                raise web.HTTPForbidden(text="This device cannot start an agent.")
            agent, command = agent_launch.launch_command(data["agent"], tool_search_path(), self.home)
        if replaces:
            original = self.db.execute("SELECT launch_directory FROM new_sessions WHERE id = ?", (replaces,)).fetchone()
            if original:
                requested_folder = original[0]
        folder = self.folder(device, project_id, requested_folder)
        override = str(folder) if requested_folder is not None else None
        active = await self.tmux.sessions(project.socket) if replaces else ()
        recorded = self.db.execute(
            "SELECT owner, project, socket, label, replaces, login, launch_directory, agent, result FROM new_sessions WHERE id = ?",
            (identity,)).fetchone()
        if recorded:
            if (device.name, project_id, project.socket, title, replaces, login, override, agent) != recorded[:8]:
                raise web.HTTPConflict(text="This session request ID is already in use.")
            if identity in self.pending:
                return await asyncio.shield(self.pending[identity])
            if recorded[8] is not None:
                return json.loads(recorded[8])
            return await self.recover(identity, project.socket, project_id, title, login)

        if not folder.is_dir() or folder.resolve() != folder:
            raise web.HTTPConflict(text="The launch directory is unavailable on this host.")
        conversation = None
        if login:
            command = login_command(login)
            if command is None:
                raise web.HTTPConflict(text="This sign-in tool is not installed on the host.")
        if replaces:
            thread, home = self.authorize_replacement(replaces, project_id, project.socket, title, active)
            if thread:
                if not device.control:
                    raise web.HTTPForbidden(text="This device cannot resume Codex conversations.")
                if not RESUME_ID.fullmatch(thread) or not home or not Path(home).is_absolute():
                    raise web.HTTPConflict(text="The saved Codex conversation could not be verified.")
                path = tool_search_path()
                executable = shutil.which("codex", path=path)
                if not executable:
                    raise web.HTTPConflict(text="Codex is not installed on the host.")
                conversation = thread, home
                command = ["/bin/sh", "-c", CODEX_RESUME_SCRIPT, "resume-codex", tmux_arguments.literal(path),
                           tmux_arguments.literal(home), tmux_arguments.literal(executable), thread, agent_launch.login_shell()]
        with self.db:
            self.db.execute("""INSERT INTO new_sessions(id, owner, project, socket, label, replaces, login, launch_directory, agent)
                               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                            (identity, device.name, project_id, project.socket, title, replaces, login, override, agent))
            if conversation:
                self.remember_codex(project.socket, self.tmux_name(identity), conversation, time.time_ns())
        task = asyncio.create_task(self.launch(identity, project_id, replace(project, directory=folder), title, login, command))
        self.pending[identity] = task
        return await asyncio.shield(task)

    def authorize_replacement(self, identity, project, socket, label, active):
        original = self.db.execute("""
            SELECT project, socket, COALESCE(display_label, label), codex_thread, codex_home FROM new_sessions
            WHERE id = ? AND login IS NULL AND json_extract(result, '$.state') = 'created'
        """, (identity,)).fetchone()
        if not original or original[:3] != (project, socket, label):
            raise web.HTTPNotFound(text="This managed session is unavailable for recovery.")
        if any(item.backend_name == self.tmux_name(identity) for item in active):
            raise web.HTTPConflict(text="The original shell is still running.")
        replacement = self.db.execute("""
            SELECT 1 FROM new_sessions WHERE replaces = ?
            AND (result IS NULL OR json_extract(result, '$.state') = 'created') LIMIT 1
        """, (identity,)).fetchone()
        if replacement:
            raise web.HTTPConflict(text="A replacement shell has already been requested.")
        return original[3:]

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
        return self.record(identity, "created", session=updated.payload())

    @staticmethod
    def tmux_name(identity, login=None):
        return f"{LOGIN_PREFIX}{identity}" if login else f"gitkittie-{identity}"

    def record(self, identity, state, **values):
        result = {"state": state, **values}
        with self.db:
            self.db.execute("""
                UPDATE new_sessions SET result = ?, last_live_boot = CASE WHEN ? = 'created' AND login IS NULL THEN ? END,
                    last_used_at = MAX(COALESCE(last_used_at, 0), COALESCE(?, 0))
                WHERE id = ?
            """, (json.dumps(result), state, self.boot_id, values.get("session", {}).get("last_used_at"), identity))
        return result
