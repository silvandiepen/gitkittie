"""Continuing a Claude Code session on another account of the same agent."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import agent_launch
import conversations
import new_sessions
from new_sessions import NewSessions, Project
from terminal_host import Device, Host, Tmux, Viewer, create_app

SESSION = "0b3c1d7e-5f2a-4c8d-9e1f-a1b2c3d4e5f6"
BODY = "{}\n"


def script(path, body):
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(0o755)


class CopyTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-account-copy-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.home = self.root / "home"
        for account in (".claude", ".claude-work"):
            (self.home / account).mkdir(parents=True)
        self.folder = self.root / "project"
        self.folder.mkdir()
        self.slug = conversations.project_slug(self.folder)
        self.source = self.home / ".claude" / "projects" / self.slug / f"{SESSION}.jsonl"
        self.source.parent.mkdir(parents=True)
        self.source.write_text(BODY * 3)
        self.target_folder = self.home / ".claude-work" / "projects" / self.slug
        self.target = self.target_folder / f"{SESSION}.jsonl"

    def copy(self, account=".claude-work", source=None):
        return conversations.copy_claude_conversation(self.home, source or self.source, account)

    def test_the_file_lands_only_in_the_target_projects_folder_with_private_modes(self):
        other = self.home / ".claude" / "projects" / self.slug / "other.jsonl"
        other.write_text("x")
        self.assertEqual(self.copy(), self.target)
        self.assertEqual(self.target.read_text(), BODY * 3)
        self.assertEqual(sorted(path.name for path in self.target_folder.iterdir()), [self.target.name])
        self.assertEqual(oct(self.target_folder.stat().st_mode & 0o777), "0o700")
        self.assertEqual(oct(self.target.stat().st_mode & 0o777), "0o600")
        self.assertEqual(self.source.read_text(), BODY * 3)
        self.assertEqual(sorted(path.name for path in (self.home / ".claude").rglob("*") if path.is_file()),
                         sorted([other.name, self.source.name]))

    def test_an_older_copy_is_replaced_and_a_newer_or_larger_one_is_kept(self):
        self.target_folder.mkdir(parents=True)
        self.target.write_text("old\n")
        os.utime(self.target, (1000, 1000))
        self.copy()
        self.assertEqual(self.target.read_text(), BODY * 3)
        # A target that is newer and at least as large stays.
        os.utime(self.source, (500, 500))
        self.target.write_text("kept, longer than the source\n")
        os.utime(self.target, (2000, 2000))
        self.copy()
        self.assertEqual(self.target.read_text(), "kept, longer than the source\n")
        # A newer source replaces a larger target, and a larger source replaces a newer target.
        os.utime(self.source, (9000, 9000))
        self.copy()
        self.assertEqual(self.target.read_text(), BODY * 3)
        os.utime(self.source, (500, 500))
        self.target.write_text("x\n")
        os.utime(self.target, (2000, 2000))
        self.copy()
        self.assertEqual(self.target.read_text(), BODY * 3)
        self.assertEqual([path.name for path in self.target_folder.iterdir()], [self.target.name])

    def test_links_and_paths_outside_the_accounts_are_refused(self):
        self.target_folder.mkdir(parents=True)
        victim = self.root / "victim"
        victim.write_text("do not touch")
        self.target.symlink_to(victim)
        with self.assertRaises(conversations.CopyRefused):
            self.copy()
        self.assertEqual(victim.read_text(), "do not touch")
        self.target.unlink()
        shutil.rmtree(self.target_folder)
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        self.target_folder.symlink_to(elsewhere)
        with self.assertRaises(conversations.CopyRefused):
            self.copy()
        self.assertEqual(list(elsewhere.iterdir()), [])
        self.target_folder.unlink()
        linked = self.source.parent / "linked.jsonl"
        linked.symlink_to(self.source)
        with self.assertRaises(conversations.CopyRefused):
            self.copy(source=linked)
        outside = self.root / "outside" / "projects" / self.slug / f"{SESSION}.jsonl"
        outside.parent.mkdir(parents=True)
        outside.write_text(BODY)
        with self.assertRaises(conversations.CopyRefused):
            self.copy(source=outside)
        for account in (".claude", ".claude-missing", "../.claude-work"):
            with self.subTest(account), self.assertRaises(conversations.CopyRefused):
                self.copy(account)
        self.assertFalse(self.target_folder.exists())


@unittest.skipUnless(shutil.which("tmux"), "tmux is required")
class ContinueTests(unittest.IsolatedAsyncioTestCase):
    boot = "boot-1"
    mac = Device("Mac", True, projects=frozenset({"website"}))

    async def asyncSetUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-account-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.home = self.root / "home"
        for account in (".claude", ".claude-work", ".claude-spare"):
            (self.home / account).mkdir(parents=True)
            (self.home / account / ".claude.json" if account != ".claude" else self.home / ".claude.json").write_text(
                json.dumps({"oauthAccount": {"organizationName": account}}))
        self.project = self.root / "project"
        self.project.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        script(self.bin / "claude", "exit 0\n")
        for patcher in (patch.object(agent_launch, "login_shell", return_value="/bin/zsh"),
                        patch.object(new_sessions, "tool_search_path", return_value=f"{self.bin}:/usr/bin:/bin")):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.launched = []
        self.fail_launch = False

        async def launch(sessions, identity, project_id, project, title, login, command, note=None):
            self.launched.append({"title": title, "command": command, "directory": project.directory})
            if self.fail_launch:
                raise web.HTTPServiceUnavailable(text="Could not verify the launch.")
            return sessions.record(identity, "created", session={"id": "$99", "name": title})

        launcher = patch.object(NewSessions, "launch", launch)
        launcher.start()
        self.addCleanup(launcher.stop)
        self.socket = str(self.root / "tmux.sock")
        self.addCleanup(lambda: subprocess.run(["tmux", "-S", self.socket, "kill-server"], capture_output=True))
        self.state, self.working = "idle", 0
        self.path = self.conversation(".claude")
        self.credentials = {
            "a" * 32: self.mac,
            "b" * 32: Device("Viewer", False, projects=frozenset({"website"})),
            "c" * 32: Device("Other", True, projects=frozenset({"website"})),
            "e" * 32: Device("Elsewhere", True, projects=frozenset({"other"})),
        }
        self.host = Host(Tmux("tmux", {"project": self.socket}, share_seconds=0), self.credentials, boot_id=self.boot,
                         restart_db=self.root / "restarts.sqlite3",
                         projects={"website": Project("Website", self.project, "project")})
        self.sessions = self.host.new_sessions
        self.sessions.home = self.home
        resolve = Tmux.resolve

        async def resolved(tmux, *args, **options):
            session = await resolve(tmux, *args, **options)
            return replace(session, agent_name="claude", agent_state=self.state, subagents_working=self.working)

        for patcher in (patch.object(Tmux, "resolve", resolved),
                        patch.object(Host, "conversation_file", lambda host, session, *fields: self.path)):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.client = TestClient(TestServer(create_app(self.host)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    def conversation(self, account):
        path = self.home / account / "projects" / conversations.project_slug(self.project) / f"{SESSION}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(BODY * 2)
        return path

    async def start(self, name=None, agent=None):
        identity = uuid4().hex
        name = name or f"gitkittie-{identity}"
        subprocess.run(["tmux", "-S", self.socket, "new-session", "-d", "-s", name, "-c", str(self.project),
                        "sleep", "600"], check=True)
        subprocess.run(["tmux", "-S", self.socket, "set-option", "-t", name, "@gitkittie_label", "Refactor",
                        ";", "set-option", "-t", name, "@gitkittie_project", "website"], check=True)
        if name.startswith("gitkittie-"):
            with self.sessions.db:
                self.sessions.db.execute("""
                    INSERT INTO new_sessions(id, owner, project, socket, label, result, agent, last_live_boot,
                                             claude_session, claude_account)
                    VALUES (?, 'Mac', 'website', 'project', 'Refactor', '{"state": "created"}', ?, ?, ?, '.claude')
                """, (identity, agent, self.boot, SESSION))
        session = next(item for item in await self.host.tmux.sessions("project") if item.backend_name == name)
        return session

    def alive(self):
        result = subprocess.run(["tmux", "-S", self.socket, "list-sessions", "-F", "#{session_name}"],
                                capture_output=True, text=True)
        return result.stdout.split()

    async def post(self, session, account, token="a", request_id=None, **extra):
        body = {"socket": "project", "id": session.id, "generation": session.generation, "account": account,
                "request_id": request_id or uuid4().hex, **extra}
        async with self.client.post("/v1/session-account", json=body,
                                    headers={"Authorization": f"Bearer {token * 32}"}) as response:
            text = await response.text()
            return response.status, json.loads(text) if response.content_type == "application/json" else text

    @property
    def target(self):
        return self.home / ".claude-work" / "projects" / conversations.project_slug(self.project) / f"{SESSION}.jsonl"

    async def test_a_managed_session_continues_with_its_model_and_permissions_and_the_old_one_closes(self):
        agent = json.dumps({"tool": "claude", "model": "sonnet", "permissions": "plan", "account": None})
        session = await self.start(agent=agent)
        status, body = await self.post(session, ".claude-work")
        self.assertEqual(status, 200, body)
        self.assertEqual(body["closed"], True)
        self.assertEqual(body["session"]["name"], "Refactor")
        self.assertEqual(self.launched[0]["command"][4],
                         f"env CLAUDE_CONFIG_DIR={self.home / '.claude-work'} claude --resume {SESSION} "
                         "--model sonnet --permission-mode plan; exec /bin/zsh -l")
        self.assertEqual((self.launched[0]["title"], self.launched[0]["directory"]), ("Refactor", self.project))
        self.assertEqual(self.target.read_text(), BODY * 2)
        self.assertNotIn(session.backend_name, self.alive())
        row = self.sessions.db.execute("SELECT claude_session, claude_account, agent, owner FROM new_sessions "
                                       "WHERE replaces IS NULL AND id != ?", (session.backend_name[10:],)).fetchone()
        self.assertEqual(row[:2], (SESSION, ".claude-work"))
        self.assertEqual(json.loads(row[2]), {"tool": "claude", "model": "sonnet", "permissions": "plan",
                                              "account": ".claude-work"})

    async def test_a_session_started_outside_terminal_carries_no_model_or_permission_words(self):
        session = await self.start(name="plain")
        status, body = await self.post(session, ".claude-spare")
        self.assertEqual(status, 200, body)
        self.assertEqual(self.launched[0]["command"][4],
                         f"env CLAUDE_CONFIG_DIR={self.home / '.claude-spare'} claude --resume {SESSION}; exec /bin/zsh -l")
        self.assertNotIn("plain", self.alive())

    async def test_a_repeated_request_id_does_not_launch_twice(self):
        session = await self.start()
        request_id = uuid4().hex
        first = await self.post(session, ".claude-work", request_id=request_id)
        second = await self.post(session, ".claude-work", request_id=request_id)
        self.assertEqual((first[0], second[0]), (200, 200))
        self.assertEqual(second[1]["session"], first[1]["session"])
        self.assertEqual(len(self.launched), 1)

    async def test_unknown_and_current_accounts_are_refused(self):
        session = await self.start()
        for account in (".claude-nobody", "../.claude-work", ".claude", "", None, 3):
            with self.subTest(account):
                status, _ = await self.post(session, account)
                self.assertEqual(status, 400)
        self.assertEqual((self.launched, self.alive()), ([], [session.backend_name]))
        self.assertFalse(self.target.exists())

    async def test_a_view_only_device_and_a_device_outside_the_project_get_403(self):
        session = await self.start()
        self.assertEqual((await self.post(session, ".claude-work", token="b"))[0], 403)
        self.assertEqual((await self.post(session, ".claude-work", token="e"))[0], 403)
        self.host.controllers[("project", session.id, session.generation)] = Viewer(
            "x", None, True, device_name="Other")
        self.assertEqual((await self.post(session, ".claude-work"))[0], 403)
        self.assertEqual((self.launched, self.alive(), self.target.exists()), ([], [session.backend_name], False))

    async def test_nothing_happens_while_the_agent_works(self):
        session = await self.start()
        for state, working in (("running", 0), ("idle", 2)):
            self.state, self.working = state, working
            status, body = await self.post(session, ".claude-work")
            self.assertEqual((status, body), (409, "The agent is working. Wait until it is idle."))
        self.assertEqual((self.launched, self.alive(), self.target.exists()), ([], [session.backend_name], False))

    async def test_without_a_conversation_the_request_is_refused(self):
        session = await self.start()
        self.path = None
        self.assertEqual((await self.post(session, ".claude-work"))[0], 409)
        self.assertEqual(self.launched, [])

    async def test_the_old_session_stays_when_the_launch_fails(self):
        session = await self.start()
        self.fail_launch = True
        status, _ = await self.post(session, ".claude-work")
        self.assertEqual(status, 503)
        self.assertEqual(self.alive(), [session.backend_name])

    async def test_the_inventory_names_the_remembered_account_of_a_managed_session(self):
        session = await self.start()
        async with self.client.get("/v1/sessions", headers={"Authorization": f"Bearer {'a' * 32}"}) as response:
            listed = {item["backend_name"]: item for item in (await response.json())["sessions"]}
        self.assertEqual(listed[session.backend_name]["account"], ".claude")
        await self.start(name="plain")
        async with self.client.get("/v1/sessions", headers={"Authorization": f"Bearer {'a' * 32}"}) as response:
            listed = {item["backend_name"]: item for item in (await response.json())["sessions"]}
        self.assertNotIn("account", listed["plain"])
        # A managed session names the first session of its restore chain; a plain one has none.
        self.assertEqual(listed[session.backend_name]["lineage"], session.backend_name.removeprefix("gitkittie-"))
        self.assertNotIn("lineage", listed["plain"])


if __name__ == "__main__":
    unittest.main()
