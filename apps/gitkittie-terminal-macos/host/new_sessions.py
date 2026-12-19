"""Launch persistent tmux shells in authorized locations."""

import asyncio
import json
import os
import re
import shutil
import sqlite3
import time
from dataclasses import dataclass, replace
from pathlib import Path
from uuid import UUID, uuid4

from aiohttp import web
import agent_launch
import conversations
import focus
import session_git
import tmux_arguments
from agent_setup import AgentSetup, usage_installed
from agent_usage import AgentUsage
from usage_history import UsageHistory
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


# A moved Codex session also keeps its model and permission words, which arrive as the script's remaining arguments.
CODEX_MOVE_SCRIPT = """
tool_path="$1"; codex_home="$2"; executable="$3"; thread="$4"; shell="$5"
shift 5
PATH="$tool_path" CODEX_HOME="$codex_home" "$executable" resume "$thread" --no-alt-screen "$@"
exec "$shell" -l
"""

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


def usage_history_for(db):
    """The usage samples file next to the host's state database, or None for a database that is not a file."""
    try:
        path = db.execute("PRAGMA database_list").fetchone()[2]
        return UsageHistory(Path(path).with_suffix(".usage.sqlite3")) if path else None
    except (sqlite3.Error, OSError):
        return None


def focus_command_for(db, tmux):
    """Install `gitkittie-focus` next to the host's state database and return its path, or None for a database that is
    not a file or a folder that cannot be written."""
    try:
        path = db.execute("PRAGMA database_list").fetchone()[2]
        return focus.install_shim(Path(path).parent / "agent-commands", tmux.executable) if path else None
    except (sqlite3.Error, OSError):
        return None


class NewSessions:
    def __init__(self, tmux, projects, db, boot_id=None, agent_instructions=None):
        self.tmux = tmux
        self.focus_command = focus_command_for(db, tmux)
        self.projects = dict(projects)
        if tmux.sockets:
            self.projects[HOME_DESTINATION] = Project("Home Folder", Path.home().resolve(), next(iter(tmux.sockets)))
        self.db = db
        self.boot_id = boot_id
        self.home = Path.home()
        self.agent_setup = AgentSetup(agent_instructions)
        self.usage = AgentUsage(lambda folder: bool(usage_installed("claude", folder)), history=usage_history_for(db))
        self.pending = {}
        self.restoring = asyncio.Lock()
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
            for column, kind in (("worktree", "TEXT"), ("last_used_at", "INTEGER"), ("codex_thread", "TEXT"),
                                 ("codex_home", "TEXT"), ("codex_observed_at", "INTEGER"),
                                 ("claude_session", "TEXT"), ("claude_account", "TEXT"),
                                 ("claude_observed_at", "INTEGER"), ("forgotten_at", "INTEGER")):
                if column not in columns:
                    db.execute(f"ALTER TABLE new_sessions ADD COLUMN {column} {kind}")
            db.execute("CREATE INDEX IF NOT EXISTS session_replacement ON new_sessions(replaces)")
            # Crew roles of agents Terminal did not start (their sessions have no agent record): by tmux session name.
            db.execute("CREATE TABLE IF NOT EXISTS session_crews (backend_name TEXT PRIMARY KEY, crew TEXT NOT NULL)")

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

    def agent_info(self, device):
        """Names and capability flags of the installed agents, for devices that see the agents."""
        if not device.control or not device.session_destinations:
            return {}
        return agent_launch.info(tool_search_path(), self.home)

    def agent_usage(self, device, hidden=()):
        """Usage per agent account, for devices that may also see the agents. Nothing else leaves the host.

        `hidden` are accounts ("claude/.claude-work") the device hides, so the recommendation never picks them."""
        if not device.control or not device.session_destinations:
            return []
        return self.usage.report(tool_search_path(), self.home, excluded=set(hidden))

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

    def worktree_root(self):
        row = self.db.execute("SELECT worktree_root FROM host_settings WHERE singleton = 1").fetchone()
        return session_git.effective_root(row[0] if row else None, self.home)

    def recorded_worktree(self, backend_name):
        """What the host saved when it created this session's worktree, or None for any other session."""
        match = re.fullmatch(r"gitkittie-([0-9a-f]{32})", backend_name or "")
        row = self.db.execute("SELECT worktree FROM new_sessions WHERE id = ?", (match[1],)).fetchone() if match else None
        return json.loads(row[0]) if row and row[0] else None

    def worktree_records(self, path):
        """Every worktree record the host saved for this folder, as (session id, record)."""
        rows = self.db.execute("SELECT id, worktree FROM new_sessions WHERE worktree IS NOT NULL").fetchall()
        return [(identity, record) for identity, raw in rows if (record := json.loads(raw)).get("path") == path]

    def forget_worktree(self, path):
        """A removed worktree can no longer be restored into: take its sessions out of the recoverable list."""
        with self.db:
            for identity, _ in self.worktree_records(path):
                self.db.execute("UPDATE new_sessions SET forgotten_at = ? WHERE id = ? AND forgotten_at IS NULL",
                                (int(time.time()), identity))

    async def worktree_plan(self, device, project_id, path, branch, base=None):
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot start sessions with a worktree.")
        folder = self.folder(device, project_id, path)
        return await asyncio.to_thread(session_git.plan_worktree, folder, branch, self.worktree_root(), tool_search_path(), base)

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

    def remember_claude(self, socket, backend_name, session_id, account, observed_at):
        """Remember the Claude Code conversation of a live managed session. Both values come from a located file."""
        if (not re.fullmatch(r"gitkittie-[0-9a-f]{32}", backend_name) or not agent_launch.CLAUDE_SESSION.fullmatch(session_id)
                or account not in {folder.name for folder in
                                   agent_launch.account_folders(agent_launch.AGENTS["claude"], self.home)}):
            return
        with self.db:
            self.db.execute("""
                UPDATE new_sessions SET claude_session = ?, claude_account = ?, claude_observed_at = ?
                WHERE id = ? AND socket = ? AND last_live_boot IS NOT ''
                AND (claude_observed_at IS NULL OR claude_observed_at < ?)
            """, (session_id, account, observed_at, backend_name.removeprefix("gitkittie-"), socket, observed_at))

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
            SELECT original.id, original.project, original.socket, COALESCE(original.display_label, original.label), original.launch_directory, original.last_live_boot, original.last_used_at, original.codex_thread, original.claude_session, original.worktree
            FROM new_sessions original
            WHERE original.login IS NULL AND original.forgotten_at IS NULL
            AND json_extract(original.result, '$.state') = 'created' AND NOT EXISTS (
                SELECT 1 FROM new_sessions replacement WHERE replacement.replaces = original.id
                AND (replacement.result IS NULL OR json_extract(replacement.result, '$.state') = 'created')
            ) ORDER BY (COALESCE(original.last_live_boot, '') NOT IN ('', ?)) DESC, original.last_used_at DESC, original.rowid DESC
        """, (self.boot_id,))
        result = []
        for identity, project_id, socket, title, folder, last_live_boot, used_at, codex_thread, claude_session, worktree in rows:
            project = self.projects.get(project_id)
            if (project_id in allowed and project and project.socket == socket and socket in active
                    and self.tmux_name(identity) not in active[socket]):
                item = {"id": identity, "project": project_id, "name": title}
                if self.boot_id and last_live_boot and last_live_boot != self.boot_id:
                    item["interrupted_by_reboot"] = True
                if codex_thread:
                    item["resumes_codex"] = True
                elif claude_session:
                    item["resumes_claude"] = True
                if used_at:
                    item["last_used_at"] = used_at
                if folder is not None:
                    item["directory"] = folder
                if worktree and (found := json.loads(worktree)).get("path") and Path(found["path"]).is_dir():
                    item["worktree"] = {"branch": found.get("branch"), "path": found["path"]}
                result.append(item)
                if len(result) == 20:
                    break
        return result

    def forget(self, device, identity):
        """Take a session out of the recoverable list without restoring it. Returns False when there is no such entry.

        Only a device that may start sessions in the entry's project can forget it: the same rule that lets it see the
        entry. The record stays (a restore chain may still point at it); it is just no longer offered."""
        if not isinstance(identity, str) or not device.control:
            return False
        row = self.db.execute("SELECT project FROM new_sessions WHERE id = ? AND login IS NULL AND forgotten_at IS NULL",
                              (identity,)).fetchone()
        if row is None or row[0] not in device.session_destinations:
            return False
        with self.db:
            self.db.execute("UPDATE new_sessions SET forgotten_at = ? WHERE id = ?", (int(time.time()), identity))
        return True

    async def restore_interrupted(self, device):
        """Restore, one at a time, every session a restart interrupted that this device may restore."""
        results, tried = [], set()
        async with self.restoring:
            while True:
                active = {}
                for socket in self.tmux.sockets:
                    try:
                        active[socket] = {session.backend_name: None for session in await self.tmux.sessions(socket)}
                    except web.HTTPException:
                        continue
                batch = [item for item in self.recoverable(device.session_destinations, active)
                         if item.get("interrupted_by_reboot") and item["id"] not in tried]
                if not batch:
                    return results
                for item in batch:
                    tried.add(item["id"])
                    request = {"request_id": uuid4().hex, "project": item["project"], "title": item["name"],
                               "replaces": item["id"]}
                    try:
                        outcome = await self.request(device, request)
                    except web.HTTPForbidden:
                        continue
                    except web.HTTPException as error:
                        results.append({"id": item["id"], "name": item["name"], "state": "failed",
                                        "message": error.text or error.reason})
                        continue
                    entry = {"id": item["id"], "name": item["name"], "state": outcome["state"]}
                    if outcome.get("message"):
                        entry["message"] = outcome["message"]
                    results.append(entry)

    async def request(self, device, data, continuation=None):
        """Start a session. A continuation is a host-built (folder, agent record, Claude conversation, account)."""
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
        restored_worktree, saved_agent = None, None
        if data.get("agent") is not None:
            if login is not None or replaces:
                raise web.HTTPBadRequest(text="An agent can only start in a new session.")
            if not device.control:
                raise web.HTTPForbidden(text="This device cannot start an agent.")
            agent, command = agent_launch.launch_command(data["agent"], tool_search_path(), self.home,
                                                         await self.crew_handles())
        if continuation:
            if login is not None or replaces or agent is not None or not device.control:
                raise web.HTTPBadRequest(text="A continued session cannot also be a sign-in, restore or new agent.")
            requested_folder, agent = continuation["folder"], continuation["agent"]
            # A moved session starts in a worktree the host just made, outside any project, like a restored one.
            restored_worktree = continuation.get("worktree")
        if replaces:
            original = self.db.execute("SELECT launch_directory, agent, claude_session, worktree FROM new_sessions WHERE id = ?",
                                       (replaces,)).fetchone()
            if original:
                requested_folder = original[0]
                restored_worktree = original[3]
                saved_agent = original[1]
                # A resumed Claude Code conversation keeps the model and permission words it was started with.
                if original[2] and original[1] and json.loads(original[1]).get("tool") == "claude":
                    agent = original[1]
        # A worktree lives outside its project, so a restore reuses the path the host recorded.
        folder = Path(requested_folder) if restored_worktree and requested_folder else self.folder(device, project_id, requested_folder)
        override = str(folder) if requested_folder is not None else None
        worktree = data.get("worktree")
        plan = None
        if worktree is not None:
            if (not isinstance(worktree, dict) or not isinstance(worktree.get("branch"), str) or login is not None
                    or replaces or continuation):
                raise web.HTTPBadRequest(text="A worktree needs a branch name and a new session.")
            if not device.control:
                raise web.HTTPForbidden(text="This device cannot start sessions with a worktree.")
            plan = await asyncio.to_thread(session_git.plan_worktree, folder, worktree["branch"].strip(),
                                           self.worktree_root(), tool_search_path(), worktree.get("base"))
            if not plan["repo"] or not plan["path"]:
                raise web.HTTPConflict(text=plan["error"] or "This folder is not inside a git repository.")
            # The session starts in the worktree, which lives outside the project, so its path is host-built.
            override = plan["path"]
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

        if plan is not None:
            if plan["error"]:
                raise web.HTTPConflict(text=plan["error"])
            folder = await asyncio.to_thread(session_git.add_worktree, plan, tool_search_path())
            plan["path"] = str(folder)
        if not folder.is_dir() or folder.resolve() != folder:
            raise web.HTTPConflict(text="The launch directory is unavailable on this host.")
        conversation, claude, note = None, None, None
        if login:
            command = login_command(login)
            if command is None:
                raise web.HTTPConflict(text="This sign-in tool is not installed on the host.")
        if continuation:
            record = json.loads(agent)
            if continuation.get("tool", "claude") == "codex":
                path = tool_search_path()
                executable = shutil.which("codex", path=path)
                if not executable:
                    raise web.HTTPConflict(text="Codex is not installed on the host.")
                account = continuation["account"]
                if (not RESUME_ID.fullmatch(continuation["session"])
                        or account not in {folder.name for folder in
                                           agent_launch.account_folders(agent_launch.AGENTS["codex"], self.home)}):
                    raise web.HTTPConflict(text="The Codex conversation could not be verified.")
                words = []
                if record.get("model"):
                    words += ["--model", record["model"]]
                words += agent_launch.AGENTS["codex"].permissions.get(record.get("permissions"), ())
                conversation = continuation["session"], str(self.home / account)
                command = ["/bin/sh", "-c", CODEX_MOVE_SCRIPT, "resume-codex", tmux_arguments.literal(path),
                           tmux_arguments.literal(str(self.home / account)), tmux_arguments.literal(executable),
                           continuation["session"], agent_launch.login_shell(), *words]
            else:
                if not shutil.which("claude", path=tool_search_path()):
                    raise web.HTTPConflict(text="Claude Code is not installed on the host.")
                command = agent_launch.claude_resume_command(
                    continuation["session"], continuation["account"], record.get("model"), record.get("permissions"), self.home,
                    record.get("crew"))
                claude = continuation["session"], continuation["account"]
        if replaces:
            thread, home, claude_session, claude_account = self.authorize_replacement(
                replaces, project_id, project.socket, title, active)
            if not thread and claude_session:
                if not device.control:
                    raise web.HTTPForbidden(text="This device cannot resume Claude Code conversations.")
                if not shutil.which("claude", path=tool_search_path()):
                    raise web.HTTPConflict(text="Claude Code is not installed on the host.")
                if conversations.claude_file(self.home, claude_session, claude_account, folder) is None:
                    note = "The Claude Code conversation is no longer on the host, so a new shell was opened instead."
                else:
                    record = json.loads(agent) if agent else {}
                    command = agent_launch.claude_resume_command(
                        claude_session, claude_account, record.get("model"), record.get("permissions"), self.home,
                        record.get("crew"))
                    claude = claude_session, claude_account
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
                # A session that switched accounts keeps the model and permission words it ran with.
                words = self.codex_words(saved_agent) if (saved_agent and "account_switch" in saved_agent) else []
                # A crew member resumes on duty (crew skill): its first message catches up and listens again.
                crew = (json.loads(saved_agent).get("crew") if saved_agent else None)
                if crew:
                    words = [*words, agent_launch.crew_prompt("codex", agent_launch.crew_choice("codex", crew), self.home)]
                if words:
                    agent = saved_agent
                    command = ["/bin/sh", "-c", CODEX_MOVE_SCRIPT, "resume-codex", tmux_arguments.literal(path),
                               tmux_arguments.literal(home), tmux_arguments.literal(executable), thread,
                               agent_launch.login_shell(), *words]
        with self.db:
            self.db.execute("""INSERT INTO new_sessions(id, owner, project, socket, label, replaces, login, launch_directory, agent, worktree)
                               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                            (identity, device.name, project_id, project.socket, title, replaces, login, override, agent,
                             json.dumps({"repo_root": plan["repo_root"], "repo": plan["repo_name"], "branch": plan["branch"],
                                         "base": plan["base"], "base_branch": plan["base_branch"],
                                         "path": plan["path"]}) if plan else restored_worktree))
            if conversation:
                self.remember_codex(project.socket, self.tmux_name(identity), conversation, time.time_ns())
        if claude:
            self.remember_claude(project.socket, self.tmux_name(identity), *claude, time.time_ns())
        task = asyncio.create_task(self.launch(identity, project_id, replace(project, directory=folder), title, login,
                                               command, note))
        self.pending[identity] = task
        return await asyncio.shield(task)

    def authorize_replacement(self, identity, project, socket, label, active):
        original = self.db.execute("""
            SELECT project, socket, COALESCE(display_label, label), codex_thread, codex_home, claude_session, claude_account FROM new_sessions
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

    async def launch(self, identity, project_id, project, title, login, command, note=None):
        try:
            name = self.tmux_name(identity, login)
            directory = tmux_arguments.directory(str(project.directory))
            code, _, _ = await self.tmux.run(
                project.socket, "new-session", "-d", "-s", name, "-c", directory, *self.focus_environment(login), *command,
                allow_start=True)
            if code:
                return self.record(identity, "failed", message="The host could not start the shell.")
            return await self.recover(identity, project.socket, project_id, title, login, note)
        except (OSError, web.HTTPException):
            # Keep the incomplete record for reconciliation if tmux accepted
            # the launch but its acknowledgement was lost.
            raise web.HTTPServiceUnavailable(text="Could not verify the launch. Retry to check the same request.")
        finally:
            self.pending.pop(identity, None)

    def focus_environment(self, login):
        """tmux `-e` words that give an agent session its way to say what it works on: GITKITTIE_FOCUS names the
        command, and its folder leads PATH so the plain `gitkittie-focus` works too. Login sessions get neither."""
        if self.focus_command is None or login:
            return []
        path = os.pathsep.join(part for part in (str(self.focus_command.parent), os.environ.get("PATH", "")) if part)
        return ["-e", f"{focus.ENV_NAME}={self.focus_command}", "-e", f"PATH={path}"]

    def remember_name(self, backend_name, label):
        if re.fullmatch(r"gitkittie-[0-9a-f]{32}", backend_name):
            with self.db:
                self.db.execute("""
                    UPDATE new_sessions SET display_label = ?,
                        result = CASE WHEN json_extract(result, '$.state') = 'created'
                            THEN json_set(result, '$.session.name', ?) ELSE result END
                    WHERE id = ? AND login IS NULL
                """, (label, label, backend_name.removeprefix("gitkittie-")))

    def claude_accounts(self):
        """Account folder of each managed session's remembered Claude conversation, from the database only."""
        return {f"gitkittie-{identity}": account for identity, account in self.db.execute(
            "SELECT id, claude_account FROM new_sessions WHERE claude_account IS NOT NULL AND last_live_boot = ?",
            (self.boot_id,))} if self.boot_id else {}

    def lineages(self, backend_names):
        """The first session of each managed session's restore chain, as {backend name: id}.

        A restored session is a new tmux session that replaces the one a restart interrupted, so its id changes while
        the chain's first id does not. Clients key what they remember about a session (such as its sidebar folder) by it.
        """
        found = {}
        for backend_name in backend_names:
            match = re.fullmatch(r"gitkittie-([0-9a-f]{32})", backend_name or "")
            if not match:
                continue
            identity, seen = match[1], set()
            while identity not in seen:
                seen.add(identity)
                row = self.db.execute("SELECT replaces FROM new_sessions WHERE id = ?", (identity,)).fetchone()
                if not row or not row[0]:
                    break
                identity = row[0]
            found[backend_name] = identity
        return found

    def claude_choices(self, backend_name):
        """The model and permission level a managed session's Claude Code was started with."""
        if not re.fullmatch(r"gitkittie-[0-9a-f]{32}", backend_name):
            return None, None
        row = self.db.execute("SELECT agent FROM new_sessions WHERE id = ? AND login IS NULL",
                              (backend_name.removeprefix("gitkittie-"),)).fetchone()
        try:
            record = json.loads(row[0]) if row and row[0] else {}
        except ValueError:
            record = {}
        if not isinstance(record, dict) or record.get("tool") != "claude":
            return None, None
        return record.get("model"), record.get("permissions")

    def agent_choice(self, backend_name):
        """The agent record (tool, model, permissions, account) a managed session was started or last switched with."""
        if not re.fullmatch(r"gitkittie-[0-9a-f]{32}", backend_name):
            return None
        row = self.db.execute("SELECT agent FROM new_sessions WHERE id = ? AND login IS NULL",
                              (backend_name.removeprefix("gitkittie-"),)).fetchone()
        try:
            record = json.loads(row[0]) if row and row[0] else None
        except ValueError:
            return None
        return record if isinstance(record, dict) and record.get("tool") in ("claude", "codex") else None

    def remember_agent_choice(self, backend_name, tool, permission=None, model=None):
        """Keep a confirmed switch, so a restore starts the agent as it now runs."""
        record = self.agent_choice(backend_name)
        if record is None or record.get("tool") != tool or (permission is None and model is None):
            return
        if permission is not None:
            record["permissions"] = permission
        if model is not None:
            record["model"] = model
        with self.db:
            self.db.execute("UPDATE new_sessions SET agent = ? WHERE id = ? AND login IS NULL",
                            (json.dumps(record, sort_keys=True), backend_name.removeprefix("gitkittie-")))

    def remember_crew(self, backend_name, tool, crew):
        """Record (or with None, drop) a session's crew role. A session Terminal started keeps it in its agent record,
        so a restore resumes it on duty; any other session keeps it by name while it runs. True when recorded."""
        record = self.agent_choice(backend_name)
        if record is not None and record.get("tool") == tool:
            if crew is None:
                record.pop("crew", None)
            else:
                record["crew"] = crew
            with self.db:
                self.db.execute("UPDATE new_sessions SET agent = ? WHERE id = ? AND login IS NULL",
                                (json.dumps(record, sort_keys=True), backend_name.removeprefix("gitkittie-")))
            return True
        if not isinstance(backend_name, str) or not backend_name:
            return False
        with self.db:
            if crew is None:
                self.db.execute("DELETE FROM session_crews WHERE backend_name = ?", (backend_name,))
            else:
                self.db.execute("INSERT OR REPLACE INTO session_crews (backend_name, crew) VALUES (?, ?)",
                                (backend_name, json.dumps(crew, sort_keys=True)))
        return True

    async def crew_handles(self, except_backend=None):
        """The handles running crew members on this host hold, by board: a new member takes a free one
        (agent_launch.crew_handle). Sessions that no longer run hold none."""
        live = set()
        for socket in self.tmux.sockets:
            try:
                live |= {session.backend_name for session in await self.tmux.sessions(socket)}
            except web.HTTPException:
                continue
        live.discard(except_backend)
        taken = {}
        rows = self.db.execute("SELECT id, agent FROM new_sessions WHERE agent IS NOT NULL AND login IS NULL").fetchall()
        for row_id, agent in rows:
            if f"gitkittie-{row_id}" not in live:
                continue
            try:
                record = json.loads(agent)
            except ValueError:
                continue
            crew = record.get("crew") if isinstance(record, dict) else None
            if isinstance(crew, dict) and isinstance(crew.get("board"), str):
                handle = crew.get("handle") or agent_launch.agent_handle(record.get("tool"), self.home)
                if handle:
                    taken.setdefault(crew["board"], set()).add(handle)
        for name, saved in self.db.execute("SELECT backend_name, crew FROM session_crews").fetchall():
            try:
                crew = json.loads(saved)
            except ValueError:
                continue
            if name in live and isinstance(crew, dict) and isinstance(crew.get("handle"), str) \
                    and isinstance(crew.get("board"), str):
                taken.setdefault(crew["board"], set()).add(crew["handle"])
        return lambda board: taken.get(board, set())

    def crew_of(self, backend_name):
        """The crew role of a session that Terminal did not start, or None."""
        row = self.db.execute("SELECT crew FROM session_crews WHERE backend_name = ?", (backend_name,)).fetchone()
        try:
            crew = json.loads(row[0]) if row else None
        except ValueError:
            return None
        return crew if isinstance(crew, dict) else None

    def forget_crews(self, live_names):
        """Drop the roles of unmanaged sessions that no longer run (a new session could reuse the name)."""
        names = [row[0] for row in self.db.execute("SELECT backend_name FROM session_crews")]
        gone = [name for name in names if name not in live_names]
        if gone:
            with self.db:
                self.db.executemany("DELETE FROM session_crews WHERE backend_name = ?", [(name,) for name in gone])

    @staticmethod
    def codex_words(agent):
        try:
            record = json.loads(agent) if agent else {}
        except ValueError:
            return []
        if not isinstance(record, dict) or record.get("tool") != "codex":
            return []
        words = []
        if isinstance(record.get("model"), str) and agent_launch.MODEL.fullmatch(record["model"]):
            words += ["--model", record["model"]]
        return words + list(agent_launch.AGENTS["codex"].permissions.get(record.get("permissions"), ()))

    def retarget_account(self, backend_name, tool, session_id, account, observed_at, *, permission=None, model=None):
        """Point a managed session's saved conversation at another account of the same agent, for its restart.

        Claude Code resumes from `claude_account`, Codex from `codex_home`; the agent record names the account too
        (and `account_switch`, which makes a Codex restart keep its model and permission words). Nothing here moves
        a file: the caller copied the conversation to the account first.
        """
        if not re.fullmatch(r"gitkittie-[0-9a-f]{32}", backend_name):
            raise web.HTTPConflict(text="Only sessions started by Agents can switch account.")
        if account not in {item.name for item in agent_launch.account_folders(agent_launch.AGENTS[tool], self.home)}:
            raise web.HTTPConflict(text="That account is unavailable on this host.")
        identity = backend_name.removeprefix("gitkittie-")
        record = self.agent_choice(backend_name) or {"tool": tool, "model": None, "permissions": None}
        if record.get("tool") != tool:
            raise web.HTTPConflict(text="This session runs a different agent.")
        record["account"] = account
        record["account_switch"] = True
        if permission in agent_launch.AGENTS[tool].permissions:
            record["permissions"] = permission
        if isinstance(model, str) and agent_launch.MODEL.fullmatch(model):
            record["model"] = model
        with self.db:
            if tool == "claude":
                self.db.execute("""UPDATE new_sessions SET claude_session = ?, claude_account = ?, claude_observed_at = ?, agent = ?
                                   WHERE id = ? AND login IS NULL""",
                                (session_id, account, observed_at, json.dumps(record, sort_keys=True), identity))
            else:
                self.db.execute("""UPDATE new_sessions SET codex_thread = ?, codex_home = ?, codex_observed_at = ?, agent = ?
                                   WHERE id = ? AND login IS NULL""",
                                (session_id, str(self.home / account), observed_at, json.dumps(record, sort_keys=True), identity))

    def recorded_request(self, device, identity):
        """The pending task or stored result of an earlier request with this ID, or None."""
        row = self.db.execute("SELECT owner, result FROM new_sessions WHERE id = ?", (identity,)).fetchone()
        if row is None:
            return None
        if row[0] != device.name:
            raise web.HTTPConflict(text="This session request ID is already in use.")
        if identity in self.pending:
            return self.pending[identity]
        if row[1] is None:
            raise web.HTTPConflict(text="This request is still being completed. Try again in a moment.")
        return json.loads(row[1])

    async def recover(self, identity, socket, project_id, title, login=None, note=None):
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
        return self.record(identity, "created", session=updated.payload(), **({"message": note} if note else {}))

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
