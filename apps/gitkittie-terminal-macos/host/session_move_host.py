"""The routes that move a session between hosts (the logic is in `session_move.py`).

Hosts never talk to each other: no host holds a credential for another. The paired client already has an
authenticated connection to each of them, so it relays: it asks the source host to pack, downloads the package,
uploads it to the target host and asks that host to start the session, then tells the source where it went.

Source host                                   Target host
  POST /v1/session-move/pack                    POST /v1/session-move/inspect   (where is the repository?)
  GET  /v1/session-move/{id}/package            PUT  /v1/session-move/{id}/package
  POST /v1/session-move/{id}/finish             POST /v1/session-move/{id}/unpack  (worktree, work in progress, conversation)
  POST /v1/session-move/{id}/abort              POST /v1/session-move/{id}/start   (the agent, resumed)
                                                POST /v1/session-move/{id}/abort

Both sides need a device that may control sessions (`control`). The source's working tree is never modified, and
it is not asked to end the session: the client offers that once the target session runs.
"""

import asyncio
import hashlib
import json
import os
import shutil
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from uuid import UUID, uuid4

from aiohttp import web

import agent_launch
import agent_mode
import conversations
import new_sessions
import session_git
import session_move
from session_move import Refused

STALE_SECONDS = 12 * 3600
KEEP_MOVES_SECONDS = 90 * 24 * 3600


@dataclass
class Transfer:
    owner: str
    role: str
    directory: Path
    created: float = field(default_factory=time.time)
    package: Path | None = None
    manifest: dict | None = None
    unpacked: Path | None = None
    result: dict | None = None
    request_id: str | None = None
    # What an unpack made on the target host, so an abort or a failed start can remove exactly that.
    restored: object | None = None
    placed: list = field(default_factory=list)
    root: Path | None = None
    launch: Path | None = None
    account: str | None = None
    project: str | None = None
    chosen: tuple | None = None
    summary: dict | None = None


def conflict(error):
    return web.HTTPConflict(text=error.message)


class SessionMoves:
    def __init__(self, host):
        self.host = host
        self.db = host.restarts.db
        self.transfers: dict[str, Transfer] = {}
        self.packing: set[tuple] = set()
        folder = next((row[2] for row in self.db.execute("PRAGMA database_list") if row[1] == "main" and row[2]), None)
        self.root = (Path(folder).parent if folder else Path(tempfile.gettempdir())) / f"session-moves-{os.getuid()}"
        # Transfers live in memory only, so whatever an earlier run left behind belongs to no one.
        shutil.rmtree(self.root, ignore_errors=True)
        with self.db:
            self.db.execute("""
                CREATE TABLE IF NOT EXISTS session_moves (
                    backend_name TEXT PRIMARY KEY, target_host TEXT NOT NULL, reference TEXT, moved_at INTEGER NOT NULL
                )
            """)
            self.db.execute("DELETE FROM session_moves WHERE moved_at < ?", (int(time.time()) - KEEP_MOVES_SECONDS,))

    # ---- Shared checks ----

    def device(self, request):
        device = self.host.authenticate(request)
        if not device.control or self.host.new_sessions is None:
            raise web.HTTPForbidden(text="This device cannot move sessions.")
        return device

    @staticmethod
    def tools():
        return new_sessions.tool_search_path()

    def transfer(self, request, device, role):
        identifier = request.match_info["id"]
        found = self.transfers.get(identifier) if session_move.MOVE_ID.fullmatch(identifier) else None
        if found is None or found.owner != device.name or found.role != role:
            raise web.HTTPNotFound(text="This transfer is unknown or has ended.")
        return identifier, found

    def discard(self, identifier):
        found = self.transfers.pop(identifier, None)
        if found is not None:
            shutil.rmtree(found.directory, ignore_errors=True)

    def sweep(self):
        for identifier, found in list(self.transfers.items()):
            if time.time() - found.created > STALE_SECONDS:
                self.discard(identifier)

    async def body(self, request):
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid move request.") from None
        if not isinstance(body, dict):
            raise web.HTTPBadRequest(text="Invalid move request.")
        return body

    def moved(self, names):
        """{backend name: {host, reference, at}} for the sessions that were moved away from this host."""
        if not names:
            return {}
        rows = self.db.execute(
            f"SELECT backend_name, target_host, reference, moved_at FROM session_moves WHERE backend_name IN ({','.join('?' * len(names))})",
            list(names)).fetchall()
        return {name: {"host": target, "reference": reference, "at": at} for name, target, reference, at in rows}

    # ---- Source ----

    async def pack(self, request):
        host, device = self.host, self.device(request)
        body = await self.body(request)
        key = tuple(body.get(name) for name in ("socket", "id", "generation"))
        if not all(isinstance(item, str) for item in key) or not isinstance(body.get("full", False), bool):
            raise web.HTTPBadRequest(text="Choose a session to move.")
        if key[0] == "iterm2":
            raise web.HTTPConflict(text="Only tmux sessions can be moved.")
        session = await host.tmux.resolve(*key, read_activity=True)
        controller = host.controllers.get(key)
        if (session.kind != "tmux" or session.job_id is not None or not host.can_view(device, session)
                or (controller is not None and controller.device_name != device.name)):
            raise web.HTTPForbidden(text="This device cannot move this session.")
        agent = session.agent_name
        if agent not in conversations.AGENTS:
            raise web.HTTPConflict(text="Only Claude Code and Codex sessions can be moved.")
        if key in self.packing:
            raise web.HTTPConflict(text="This session is already being packed.")
        if host.restarts is not None and key in host.restarts.active_sessions:
            raise web.HTTPConflict(text="This session is restarting.")
        status, data, _ = await host.tmux.run(
            session.socket, "display-message", "-p", "-t", session.id,
            "#{pane_pid}\t#{pane_tty}\t#{@gitkittie_agent_state}\t#{pane_current_path}")
        fields = data.decode("utf-8", errors="replace").rstrip("\n").split("\t", 3) if status == 0 else []
        if len(fields) != 4 or not fields[3]:
            raise web.HTTPConflict(text="The host could not read the session's folder.")
        home = host.new_sessions.home
        try:
            screen = await agent_mode.TmuxPane(host.tmux, session.socket, session.id).screen()
        except agent_mode.ModeError:
            screen = None
        busy = False
        if agent == "claude" and fields[0].isdecimal():
            process = await asyncio.to_thread(conversations.claude_process, int(fields[0]), fields[1])
            busy = process is not None and await asyncio.to_thread(conversations.claude_busy, home, *process)
        problem = session_move.idle_problem(agent, session.agent_state, session.subagents_working,
                                            session.pending_approval, screen, busy)
        if problem:
            raise web.HTTPConflict(text=problem)
        located = await asyncio.to_thread(host.conversation_file, session, *fields)
        if located is None:
            raise web.HTTPConflict(text="No conversation was found for this session.")
        folder = Path(fields[3]).resolve()
        if agent == "claude":
            found = await asyncio.to_thread(conversations.claude_identity, located, home)
            if found is None:
                raise web.HTTPConflict(text="The conversation file could not be verified.")
            identity, account = found
            if conversations.project_slug(folder) != Path(located).resolve().parent.name:
                raise web.HTTPConflict(text="The conversation does not belong to the folder of this session.")
            files = await asyncio.to_thread(session_move.claude_files, Path(located).resolve(), identity)
            extra = {}
        else:
            found = await asyncio.to_thread(session_move.codex_identity, located, home)
            if found is None:
                raise web.HTTPConflict(text="The conversation file could not be verified.")
            identity, account, dated = found
            files = [(Path(located).resolve().name, Path(located).resolve())]
            extra = {"dated": dated}
        sessions = host.new_sessions
        record = sessions.agent_choice(session.backend_name) or {}
        permission = session.agent_permission if session.agent_permission in agent_mode.permissions_for(agent) else \
            (record.get("permissions") if record.get("permissions") in agent_launch.AGENTS[agent].permissions else None)
        model = session.agent_model if isinstance(session.agent_model, str) and agent_launch.MODEL.fullmatch(session.agent_model) else \
            (record.get("model") if isinstance(record.get("model"), str) and agent_launch.MODEL.fullmatch(record["model"]) else None)
        description = {"tool": agent, "id": identity, "name": (session.name.strip() or agent.title())[:80], "model": model,
                       "permissions": permission, "account": account, **extra}
        recorded = sessions.recorded_worktree(session.backend_name)
        identifier = uuid4().hex
        self.sweep()
        directory = self.root / identifier
        self.transfers[identifier] = Transfer(device.name, "source", directory)
        self.packing.add(key)
        try:
            async with host.git_lock(folder):
                done = await asyncio.to_thread(
                    session_move.pack, folder, move_id=identifier, staging=directory, session=description, transcripts=files,
                    source_name=host.name, full=bool(body.get("full")), recorded=recorded, path=self.tools())
        except Refused as error:
            self.discard(identifier)
            raise conflict(error) from None
        except BaseException:
            self.discard(identifier)
            raise
        finally:
            self.packing.discard(key)
        transfer = self.transfers[identifier]
        transfer.package, transfer.manifest = done["file"], done["manifest"]
        return web.json_response({"transfer": identifier, "manifest": done["manifest"], "size": done["size"],
                                  "sha256": done["sha256"]}, headers={"Cache-Control": "no-store"})

    async def download(self, request):
        _, transfer = self.transfer(request, self.device(request), "source")
        if transfer.package is None or not transfer.package.is_file():
            raise web.HTTPNotFound(text="The package is gone.")
        return web.FileResponse(transfer.package, headers={"Cache-Control": "no-store",
                                                           "Content-Type": "application/octet-stream"})

    async def finish(self, request):
        """The target session runs: remember where the session went. Nothing here ends or changes the session."""
        device = self.device(request)
        identifier, transfer = self.transfer(request, device, "source")
        body = await self.body(request)
        target, reference = body.get("host"), body.get("reference")
        session = body.get("session")
        if (not isinstance(target, str) or not target.strip() or len(target) > 80 or not target.isprintable()
                or not (reference is None or (isinstance(reference, str) and len(reference) <= 2000 and reference.isprintable()))
                or not isinstance(session, dict)):
            raise web.HTTPBadRequest(text="Say where the session went.")
        key = tuple(session.get(name) for name in ("socket", "id", "generation"))
        if not all(isinstance(item, str) for item in key):
            raise web.HTTPBadRequest(text="Say which session moved.")
        moved = await self.host.tmux.resolve(*key)
        if not self.host.can_view(device, moved):
            raise web.HTTPForbidden(text="This device cannot move this session.")
        with self.db:
            self.db.execute("INSERT OR REPLACE INTO session_moves(backend_name, target_host, reference, moved_at) VALUES (?, ?, ?, ?)",
                            (moved.backend_name, target.strip(), reference, int(time.time())))
        self.discard(identifier)
        return web.json_response({"recorded": True}, headers={"Cache-Control": "no-store"})

    async def abort(self, request):
        device = self.device(request)
        identifier = request.match_info["id"]
        found = self.transfers.get(identifier) if session_move.MOVE_ID.fullmatch(identifier) else None
        if found is not None and found.owner == device.name:
            if found.role == "target" and found.result is None:
                await self.rollback(found)
            self.discard(identifier)
        return web.json_response({"aborted": True}, headers={"Cache-Control": "no-store"})

    # ---- Target ----

    def known_folders(self):
        sessions = self.host.new_sessions
        folders = [row[0] for row in sessions.db.execute(
            "SELECT DISTINCT launch_directory FROM new_sessions WHERE launch_directory IS NOT NULL LIMIT 300")]
        folders += [str(project.directory) for project in sessions.projects.values()]
        root = sessions.worktree_root()
        try:
            folders += [str(child) for parent in sorted(root.iterdir())[:100] if parent.is_dir()
                        for child in sorted(parent.iterdir())[:3] if child.is_dir()]
        except OSError:
            pass
        return folders

    async def inspect(self, request):
        """Tell the client where the repository is on this host and what the session will need here."""
        device = self.device(request)
        body = await self.body(request)
        try:
            manifest = session_move.check_manifest(body.get("manifest"))
        except Refused as error:
            raise web.HTTPBadRequest(text=error.message) from None
        sessions, path = self.host.new_sessions, self.tools()
        tool = manifest["session"]["tool"]
        wanted = manifest["repo"]
        installed = shutil.which(agent_launch.AGENTS[tool].command, path=path) is not None
        accounts = await asyncio.to_thread(agent_launch.accounts, tool, sessions.home)
        named = manifest["session"]["account"]
        chosen = body.get("folder")
        if chosen is not None:
            if not isinstance(chosen, str) or len(chosen) > 4096 or "\x00" in chosen or not Path(chosen).is_absolute():
                raise web.HTTPBadRequest(text="Enter an absolute folder path on this host.")
            root = await asyncio.to_thread(session_move.repository_root, chosen, path)
            if root is None:
                raise web.HTTPConflict(text="That folder is not a git repository on this host.")
            if not await asyncio.to_thread(session_move.same_repository, root, wanted, path):
                raise web.HTTPConflict(text="That folder is a different repository.")
            roots = [root]
        else:
            roots = await asyncio.to_thread(session_move.find_repositories, wanted, hints=self.known_folders(),
                                            home=sessions.home, path=path)
        candidates = [await asyncio.to_thread(session_move.describe_repository, root, manifest, path) for root in roots]
        return web.json_response({
            "tool_installed": installed, "candidates": candidates, "needs_base": manifest["repo"]["base"] is not None,
            "account": {"requested": named, "available": any(item["id"] == named for item in accounts), "choices": accounts},
            "worktree_root": str(sessions.worktree_root()), "host_name": self.host.name,
            "can_start": installed and bool(device.session_destinations),
        }, headers={"Cache-Control": "no-store"})

    async def upload(self, request):
        device = self.device(request)
        identifier = request.match_info["id"]
        if not session_move.MOVE_ID.fullmatch(identifier):
            raise web.HTTPBadRequest(text="Invalid transfer.")
        digest = request.headers.get("X-Package-SHA256", "")
        if not session_move.SHA256.fullmatch(digest):
            raise web.HTTPBadRequest(text="The package checksum is missing.")
        length = request.content_length
        if length is None or length <= 0:
            raise web.HTTPLengthRequired(text="The package size is missing.")
        if length > session_move.MAX_PACKAGE:
            raise web.HTTPRequestEntityTooLarge(max_size=session_move.MAX_PACKAGE, actual_size=length,
                                                text="The package is larger than this host accepts.")
        existing = self.transfers.get(identifier)
        if existing is not None and (existing.owner != device.name or existing.role != "target"):
            raise web.HTTPConflict(text="This transfer ID is already in use.")
        self.sweep()
        self.discard(identifier)
        directory = self.root / identifier
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        package = directory / "package.tar"
        self.transfers[identifier] = Transfer(device.name, "target", directory, package=package)
        received = 0
        check = hashlib.sha256()
        try:
            with open(package, "wb") as sink:
                async for chunk in request.content.iter_chunked(1 << 20):
                    received += len(chunk)
                    if received > session_move.MAX_PACKAGE:
                        raise web.HTTPRequestEntityTooLarge(max_size=session_move.MAX_PACKAGE, actual_size=received)
                    check.update(chunk)
                    sink.write(chunk)
            if received != length or check.hexdigest() != digest:
                raise web.HTTPConflict(text="The package arrived damaged. Try again.")
        except BaseException:
            self.discard(identifier)
            raise
        return web.json_response({"id": identifier, "size": received}, headers={"Cache-Control": "no-store"})

    def launch_project(self, device, root):
        projects = self.host.new_sessions.projects
        for identifier, project in sorted(projects.items()):
            if (identifier != new_sessions.HOME_DESTINATION and identifier in device.session_destinations
                    and root.is_relative_to(project.directory)):
                return identifier
        if new_sessions.HOME_DESTINATION in device.session_destinations and new_sessions.HOME_DESTINATION in projects:
            return new_sessions.HOME_DESTINATION
        raise web.HTTPForbidden(text="This device cannot start sessions in that repository on this host.")

    async def unpack(self, request):
        """Unpack the package: the worktree with the commits and the work in progress, and the conversation in place.

        Nothing is running yet. `abort` (or a failed `start`) removes exactly what this made."""
        host, device = self.host, self.device(request)
        identifier, transfer = self.transfer(request, device, "target")
        body = await self.body(request)
        folder, account = body.get("folder"), body.get("account")
        if not isinstance(folder, str) or not Path(folder).is_absolute() or len(folder) > 4096 or "\x00" in folder:
            raise web.HTTPBadRequest(text="Choose the repository on this host.")
        if transfer.restored is not None:
            if transfer.chosen == (folder, account):
                return web.json_response(transfer.summary, headers={"Cache-Control": "no-store"})
            raise web.HTTPConflict(text="This transfer is already unpacked. Cancel it to choose differently.")
        sessions, path = host.new_sessions, self.tools()
        try:
            if transfer.manifest is None:
                transfer.unpacked = transfer.directory / "unpacked"
                transfer.manifest = await asyncio.to_thread(session_move.unpack, transfer.package, transfer.unpacked)
            manifest = transfer.manifest
            if manifest["id"] != identifier:
                raise Refused("This package belongs to another transfer.")
            tool, description, repo = manifest["session"]["tool"], manifest["session"], manifest["repo"]
            agent = agent_launch.AGENTS[tool]
            accounts = {item["id"] for item in await asyncio.to_thread(agent_launch.accounts, tool, sessions.home)}
            chosen_account = account if account is not None else description["account"]
            if not isinstance(chosen_account, str) or chosen_account not in accounts:
                raise Refused("Choose one of this host's signed-in accounts.")
            if not shutil.which(agent.command, path=path):
                raise Refused(f"{agent.command.title()} is not installed on this host.")
            root = await asyncio.to_thread(session_move.repository_root, folder, path)
            if root is None or not await asyncio.to_thread(session_move.same_repository, root, repo, path):
                raise Refused("That folder is not a clone of the session's repository.")
            transfer.project = self.launch_project(device, root)
            async with host.git_lock(root):
                restored = await asyncio.to_thread(session_move.restore_repository, root, transfer.unpacked, manifest,
                                                   sessions.worktree_root(), path)
            transfer.restored, transfer.root, transfer.account = restored, root, chosen_account
            if self.transfers.get(identifier) is not transfer:
                # The client cancelled while the worktree was being made: take it away again.
                await self.rollback(transfer)
                raise Refused("The move was cancelled.")
            launch = restored.worktree / repo["subdir"] if repo["subdir"] != "." else restored.worktree
            transfer.launch = launch.resolve() if launch.is_dir() else restored.worktree
            try:
                transfer.placed = await asyncio.to_thread(session_move.place_transcript, manifest, transfer.unpacked,
                                                          sessions.home, chosen_account, transfer.launch)
            except BaseException:
                await self.rollback(transfer)
                raise
        except Refused as error:
            raise conflict(error) from None
        notes = []
        if repo["branch"] and restored.branch != repo["branch"]:
            notes.append(f"The branch was renamed to {restored.branch} because {repo['branch']} already exists here.")
        transfer.chosen = (folder, account)
        transfer.summary = {"branch": restored.branch, "path": str(restored.worktree), "host_name": host.name, "notes": notes,
                            "wip": {key: manifest["wip"][key] for key in ("staged", "unstaged", "untracked")}}
        return web.json_response(transfer.summary, headers={"Cache-Control": "no-store"})

    async def rollback(self, transfer):
        """Remove the worktree, branch and conversation files an unpack made. Never touches anything else."""
        for file in transfer.placed:
            Path(file).unlink(missing_ok=True)
        if transfer.restored is not None:
            await asyncio.to_thread(transfer.restored.undo)
        transfer.placed, transfer.restored, transfer.chosen, transfer.summary = [], None, None, None

    async def start(self, request):
        """Start the agent in the unpacked worktree, resuming the moved conversation."""
        host, device = self.host, self.device(request)
        identifier, transfer = self.transfer(request, device, "target")
        body = await self.body(request)
        try:
            request_id = UUID(body["request_id"]).hex
        except (KeyError, ValueError, TypeError, AttributeError):
            raise web.HTTPBadRequest(text="A request ID is required.") from None
        if transfer.result is not None:
            if transfer.request_id == request_id:
                return web.json_response(transfer.result, headers={"Cache-Control": "no-store"})
            raise web.HTTPConflict(text="This transfer already started a session.")
        if transfer.restored is None:
            raise web.HTTPConflict(text="Unpack the package before starting the session.")
        sessions, manifest = host.new_sessions, transfer.manifest
        description, repo, restored = manifest["session"], manifest["repo"], transfer.restored
        record = json.dumps({"tool": description["tool"], "model": description["model"],
                             "permissions": description["permissions"], "account": transfer.account}, sort_keys=True)
        worktree = json.dumps({"repo_root": str(transfer.root), "repo": repo["name"], "branch": restored.branch,
                               "base": repo["base"], "base_branch": repo["base_branch"], "path": str(restored.worktree)})
        continuation = {"folder": str(transfer.launch), "agent": record, "session": description["id"],
                        "account": transfer.account, "tool": description["tool"], "worktree": worktree}
        try:
            started = await sessions.request(device, {"request_id": request_id, "project": transfer.project,
                                                      "title": description["name"]}, continuation=continuation)
            if started.get("state") != "created":
                raise Refused(started.get("message") or "The session could not be started on this host.")
        except BaseException as error:
            # Nothing runs from the new worktree, so it and the copied conversation go again; the package stays.
            await self.rollback(transfer)
            if isinstance(error, Refused):
                raise conflict(error) from None
            if isinstance(error, web.HTTPException):
                raise web.HTTPConflict(text=error.text or "The session could not be started on this host.") from None
            raise
        transfer.request_id = request_id
        transfer.result = {**transfer.summary, "session": started["session"]}
        # The package has done its job; only the reply is kept so a repeated request gets the same answer.
        shutil.rmtree(transfer.directory, ignore_errors=True)
        return web.json_response(transfer.result, headers={"Cache-Control": "no-store"})

def mount(app, host):
    moves = host.moves
    app.router.add_post("/v1/session-move/pack", moves.pack)
    app.router.add_post("/v1/session-move/inspect", moves.inspect)
    app.router.add_get("/v1/session-move/{id}/package", moves.download, allow_head=False)
    app.router.add_put("/v1/session-move/{id}/package", moves.upload)
    app.router.add_post("/v1/session-move/{id}/finish", moves.finish)
    app.router.add_post("/v1/session-move/{id}/unpack", moves.unpack)
    app.router.add_post("/v1/session-move/{id}/start", moves.start)
    app.router.add_post("/v1/session-move/{id}/abort", moves.abort)
