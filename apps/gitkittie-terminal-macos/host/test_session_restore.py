"""Restoring managed sessions after a restart: Claude Code resume, Restore All, automatic restore, restart report."""

import json
import os
import shutil
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import agent_launch
import conversations
import new_sessions
from new_sessions import NewSessions, Project
from terminal_host import Device, Host, Tmux, create_app
from unattended_restart import UnattendedRestart, read_report

SESSION = "0b3c1d7e-5f2a-4c8d-9e1f-a1b2c3d4e5f6"


def script(path, body):
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(0o755)


@unittest.skipUnless(shutil.which("tmux"), "tmux is required")
class RestoreTests(unittest.IsolatedAsyncioTestCase):
    boot = "boot-2"

    async def asyncSetUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-restore-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.home = self.root / "home"
        for account in (".claude", ".claude-work"):
            (self.home / account).mkdir(parents=True)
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

        async def launch(sessions, identity, project_id, project, title, login, command, note=None):
            self.launched.append({"title": title, "command": command, "note": note, "directory": project.directory})
            return {"state": "created", **({"message": note} if note else {})}

        launcher = patch.object(NewSessions, "launch", launch)
        launcher.start()
        self.addCleanup(launcher.stop)
        self.sockets = {"project": str(self.root / "no-server")}
        self.db_path = self.root / "restarts.sqlite3"
        self.start_host(self.boot)

    def start_host(self, boot):
        previous = getattr(self, "host", None)
        if previous is not None:
            previous.restarts.db.close()
            os.close(previous.restarts.lock_fd)
        credentials = {
            "a" * 32: Device("Mac", True, projects=frozenset({"website"})),
            "b" * 32: Device("Viewer", False, projects=frozenset({"website"})),
            "d" * 32: Device("Administrator", True, manage_host=True, projects=frozenset({"website"})),
        }
        self.host = Host(Tmux("tmux", self.sockets, share_seconds=0), credentials, restart_db=self.db_path,
                         projects={"website": Project("Website", self.project, "project")}, boot_id=boot)
        self.sessions = self.host.new_sessions
        self.sessions.home = self.home
        return self.host

    def add(self, title, boot="boot-1", *, session=None, account=None, agent=None, directory=None):
        identity = uuid4().hex
        with self.sessions.db:
            self.sessions.db.execute("""
                INSERT INTO new_sessions(id, owner, project, socket, label, result, launch_directory, agent,
                                         last_live_boot, last_used_at, claude_session, claude_account)
                VALUES (?, 'Mac', 'website', 'project', ?, '{"state": "created"}', ?, ?, ?, 1, ?, ?)
            """, (identity, title, directory, agent, boot, session, account))
        return identity

    def conversation(self, account=".claude", session=SESSION, folder=None):
        folder = folder or self.project
        path = self.home / account / "projects" / conversations.project_slug(folder) / f"{session}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("{}\n")
        return path

    mac = Device("Mac", True, projects=frozenset({"website"}))

    async def restore(self, identity, title, device=None):
        return await self.sessions.request(device or self.mac, {
            "request_id": uuid4().hex, "project": "website", "title": title, "replaces": identity})

    def test_resume_words_for_an_account_the_default_account_and_a_launch_record(self):
        def words(*arguments):
            return agent_launch.claude_resume_command(*arguments, self.home)
        self.assertEqual(words(SESSION, ".claude-work", None, None),
                         ["/bin/zsh", "-l", "-i", "-c",
                          f"env CLAUDE_CONFIG_DIR={self.home / '.claude-work'} claude --resume {SESSION}; exec /bin/zsh -l"])
        self.assertEqual(words(SESSION, ".claude", None, None)[4],
                         f"env -u CLAUDE_CONFIG_DIR claude --resume {SESSION}; exec /bin/zsh -l")
        self.assertEqual(words(SESSION, ".claude", "opus[1m]", "accept-edits")[4],
                         f"env -u CLAUDE_CONFIG_DIR claude --resume {SESSION} --model 'opus[1m]' "
                         "--permission-mode acceptEdits; exec /bin/zsh -l")
        for bad in ((SESSION + "; rm", ".claude", None, None), ("not-a-uuid", ".claude", None, None),
                    (SESSION, ".claude-other", None, None), (SESSION, "../.claude", None, None),
                    (SESSION, ".claude", "opus; rm", None), (SESSION, ".claude", None, "ask")):
            with self.subTest(bad), self.assertRaises(web.HTTPConflict):
                words(*bad)

    def test_the_claude_conversation_is_remembered_only_from_validated_sources(self):
        name = f"gitkittie-{self.add('Claude', boot=self.boot)}"
        identity = name.removeprefix("gitkittie-")

        def stored():
            return self.sessions.db.execute(
                "SELECT claude_session, claude_account FROM new_sessions WHERE id = ?", (identity,)).fetchone()
        for session, account, backend in (("../../etc/passwd", ".claude", name), (SESSION.upper(), ".claude", name),
                                          (SESSION, ".claude-unknown", name), (SESSION, "../.claude", name),
                                          (SESSION, ".claude", "gitkittie-login-" + identity), (SESSION, ".claude", "other")):
            self.sessions.remember_claude("project", backend, session, account, 5)
            self.assertEqual(stored(), (None, None), (session, account, backend))
        self.sessions.remember_claude("project", name, SESSION, ".claude-work", 5)
        self.assertEqual(stored(), (SESSION, ".claude-work"))
        # The id and account folder come from the located file, which must sit in an account's projects folder.
        path = self.conversation(".claude-work")
        self.assertEqual(conversations.claude_identity(path, self.home), (SESSION, ".claude-work"))
        outside = self.root / "elsewhere" / "projects" / "slug" / f"{SESSION}.jsonl"
        outside.parent.mkdir(parents=True)
        outside.write_text("{}\n")
        self.assertIsNone(conversations.claude_identity(outside, self.home))
        self.assertIsNone(conversations.claude_identity(self.conversation(session="not-an-id"), self.home))

    async def test_restoring_resumes_the_claude_conversation_in_the_saved_folder(self):
        self.conversation(".claude-work")
        agent = json.dumps({"tool": "claude", "model": "sonnet", "permissions": "plan", "account": None})
        identity = self.add("Claude", session=SESSION, account=".claude-work", agent=agent)
        self.assertTrue(self.sessions.recoverable({"website"}, {"project": {}})[0]["resumes_claude"])
        result = await self.restore(identity, "Claude")
        self.assertEqual(result["state"], "created")
        work = f"CLAUDE_CONFIG_DIR={self.home / '.claude-work'}"
        self.assertEqual(self.launched[0]["command"][4],
                         f"env {work} claude --resume {SESSION} --model sonnet --permission-mode plan; exec /bin/zsh -l")
        self.assertEqual(self.launched[0]["directory"], self.project)
        row = self.sessions.db.execute("SELECT claude_session, claude_account, agent FROM new_sessions WHERE replaces = ?",
                                       (identity,)).fetchone()
        self.assertEqual(row, (SESSION, ".claude-work", agent))

    async def test_a_restored_session_keeps_the_lineage_of_the_session_it_replaces(self):
        first = self.add("Shell")
        second = uuid4().hex
        third = uuid4().hex
        with self.sessions.db:
            for identity, replaces in ((second, first), (third, second)):
                self.sessions.db.execute("""
                    INSERT INTO new_sessions(id, owner, project, socket, label, result, replaces)
                    VALUES (?, 'Mac', 'website', 'project', 'Shell', '{"state": "created"}', ?)
                """, (identity, replaces))
        found = self.sessions.lineages([f"gitkittie-{first}", f"gitkittie-{third}", "gitkittie-" + "0" * 32, "plain", None])
        self.assertEqual(found, {f"gitkittie-{first}": first, f"gitkittie-{third}": first,
                                 "gitkittie-" + "0" * 32: "0" * 32})

    async def test_a_missing_conversation_file_falls_back_to_a_plain_shell(self):
        identity = self.add("Claude", session=SESSION, account=".claude")
        result = await self.restore(identity, "Claude")
        self.assertEqual(result["state"], "created")
        self.assertIn("no longer on the host", result["message"])
        self.assertEqual(self.launched[0]["command"], [])

    async def test_resuming_claude_needs_the_device_that_may_resume_codex(self):
        self.conversation()
        identity = self.add("Claude", session=SESSION, account=".claude", directory=str(self.project))
        viewer = Device("Viewer", False, projects=frozenset({"website"}))
        with self.assertRaises(web.HTTPForbidden):
            await self.restore(identity, "Claude", viewer)
        self.assertEqual(self.launched, [])

    async def test_restore_all_restores_each_interrupted_session_once_and_skips_forbidden_ones(self):
        self.conversation()
        self.add("Claude", session=SESSION, account=".claude")
        self.add("Closed on purpose", boot="")
        viewer = Device("Viewer", False, projects=frozenset({"website"}))
        self.add("Needs a folder", directory=str(self.project))
        self.assertEqual(await self.sessions.restore_interrupted(viewer), [])
        self.assertEqual(self.launched, [])
        restored = await self.sessions.restore_interrupted(self.mac)
        self.assertEqual(sorted(item["name"] for item in restored), ["Claude", "Needs a folder"])
        self.assertEqual({item["state"] for item in restored}, {"created"})
        self.assertEqual(await self.sessions.restore_interrupted(self.mac), [])
        self.assertEqual(len(self.launched), 2)

    async def test_restore_all_endpoint_lists_each_session(self):
        self.add("Shell")
        client = TestClient(TestServer(create_app(self.host)))
        await client.start_server()
        self.addAsyncCleanup(client.close)
        async with client.post("/v1/sessions/restore-all", headers={"Authorization": f"Bearer {'a' * 32}"}) as response:
            self.assertEqual(response.status, 200)
            body = await response.json()
        self.assertEqual([(item["name"], item["state"]) for item in body["sessions"]], [("Shell", "created")])
        async with client.post("/v1/sessions/restore-all", headers={"Authorization": f"Bearer {'a' * 32}"}) as response:
            self.assertEqual((await response.json())["sessions"], [])

    async def test_forget_removes_a_session_from_the_recoverable_list_and_from_restore_all(self):
        lost = self.add("Lost")
        kept = self.add("Kept")
        client = TestClient(TestServer(create_app(self.host)))
        await client.start_server()
        self.addAsyncCleanup(client.close)
        mac, viewer = ({"Authorization": f"Bearer {token * 32}"} for token in "ab")
        names = lambda: sorted(item["name"] for item in self.sessions.recoverable({"website"}, {"project": {}}))
        self.assertEqual(names(), ["Kept", "Lost"])
        async with client.post("/v1/sessions/forget", json={"id": lost}, headers=viewer) as response:
            self.assertEqual(response.status, 403)
        async with client.post("/v1/sessions/forget", json={"id": "missing"}, headers=mac) as response:
            self.assertEqual(response.status, 404)
        async with client.post("/v1/sessions/forget", json={}, headers=mac) as response:
            self.assertEqual(response.status, 404)
        async with client.post("/v1/sessions/forget", json={"id": lost}, headers=mac) as response:
            self.assertEqual(response.status, 200)
        self.assertEqual(names(), ["Kept"])
        # Forgetting twice is not an entry any more.
        async with client.post("/v1/sessions/forget", json={"id": lost}, headers=mac) as response:
            self.assertEqual(response.status, 404)
        async with client.post("/v1/sessions/restore-all", headers=mac) as response:
            self.assertEqual([item["name"] for item in (await response.json())["sessions"]], ["Kept"])
        self.assertIsNotNone(kept)

    def enable(self, value=True):
        with self.host.restarts.db:
            self.host.restarts.db.execute("""
                INSERT INTO host_settings(singleton, auto_restore) VALUES (1, ?)
                ON CONFLICT(singleton) DO UPDATE SET auto_restore = excluded.auto_restore""", (int(value),))

    async def test_automatic_restore_runs_once_per_boot_and_only_when_enabled(self):
        self.add("Shell")
        self.enable()
        self.assertTrue(await self.host.automatic_restore())
        self.assertEqual([item["title"] for item in self.launched], ["Shell"])
        self.assertTrue(await self.host.automatic_restore())
        self.start_host(self.boot)
        self.assertTrue(await self.host.automatic_restore())
        self.assertEqual(len(self.launched), 1)
        # A boot where the sockets cannot be read yet has not been looked at.
        self.start_host("boot-3")
        self.add("Second", boot="boot-2")
        self.assertFalse(await self.host.automatic_restore(failed_sockets=["project"]))
        self.assertTrue(await self.host.automatic_restore())
        self.assertEqual([item["title"] for item in self.launched], ["Shell", "Second"])

    async def test_automatic_restore_does_nothing_when_the_setting_is_off(self):
        self.add("Shell")
        self.assertTrue(await self.host.automatic_restore())
        self.enable()
        self.assertTrue(await self.host.automatic_restore())
        self.assertEqual(self.launched, [])
        self.assertEqual(len(self.sessions.recoverable({"website"}, {"project": {}})), 1)

    async def test_host_settings_are_for_the_devices_that_may_administer_the_host(self):
        client = TestClient(TestServer(create_app(self.host)))
        await client.start_server()
        self.addAsyncCleanup(client.close)

        def headers(token):
            return {"Authorization": f"Bearer {token * 32}"}

        async def inventory(token):
            async with client.get("/v1/sessions", headers=headers(token)) as response:
                return await response.json()
        before = await inventory("d")
        self.assertEqual((before["auto_restore"], before["may_edit_host_settings"]), (False, True))
        self.assertIn("unattended_restart", before)
        for token in "ab":
            async with client.post("/v1/host-settings", json={"auto_restore": True}, headers=headers(token)) as response:
                self.assertEqual(response.status, 403)
            self.assertFalse((await inventory(token))["may_edit_host_settings"])
        for body in ({"auto_restore": "yes"}, {"auto_restore": True, "other": 1}, {}):
            async with client.post("/v1/host-settings", json=body, headers=headers("d")) as response:
                self.assertEqual(response.status, 400)
        async with client.post("/v1/host-settings", json={"auto_restore": True}, headers=headers("d")) as response:
            reply = await response.json()
            self.assertEqual((response.status, reply["auto_restore"]), (200, True))
        self.assertTrue((await inventory("a"))["auto_restore"])


class UnattendedRestartTests(unittest.TestCase):
    def report(self, vault, login=0):
        calls = []

        def run(words):
            calls.append(words[0].rsplit("/", 1)[1])
            return vault if words[0].endswith("fdesetup") else (login, "") if login is not None else None
        return read_report(run, "darwin"), calls

    def test_disk_encryption_waits_at_the_unlock_screen(self):
        self.assertEqual(self.report((0, "FileVault is On.\n"))[0], {"possible": False, "reason": "disk-encryption"})

    def test_automatic_login_decides_when_disk_encryption_is_off(self):
        off = (0, "FileVault is Off.\n")
        self.assertEqual(self.report(off, 0)[0], {"possible": True, "reason": None})
        self.assertEqual(self.report(off, 1)[0], {"possible": False, "reason": "no-automatic-login"})

    def test_failed_or_unknown_checks_report_nothing(self):
        self.assertIsNone(self.report((1, "FileVault is On.\n"))[0])
        self.assertIsNone(self.report((0, "something else"))[0])
        self.assertIsNone(self.report(None)[0])
        self.assertIsNone(self.report((0, "FileVault is Off.\n"), None)[0])
        self.assertIsNone(read_report(lambda words: self.fail("must not run"), "linux"))

    def test_the_report_is_cached_for_an_hour(self):
        now = [0.0]
        calls = []

        def run(words):
            calls.append(words)
            return (0, "FileVault is On.\n")
        checker = UnattendedRestart(run, "darwin", lambda: now[0])
        self.assertEqual(checker.report(), checker.report())
        self.assertEqual(len(calls), 1)
        now[0] = 3601
        checker.report()
        self.assertEqual(len(calls), 2)


if __name__ == "__main__":
    unittest.main()
