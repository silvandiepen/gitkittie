"""Switching an agent session to a fallback subscription when its limit runs out."""

import asyncio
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

from aiohttp import WSCloseCode, WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

import agent_launch
import conversations
import limit_switch
import limit_switch_host
import new_sessions
from new_sessions import NewSessions, Project
from terminal_host import Device, Host, Tmux, create_app

SESSION = "0b3c1d7e-5f2a-4c8d-9e1f-a1b2c3d4e5f6"
THREAD = "019e1111-2222-7333-8444-555566667777"
NOW = 1_800_000_000

CLAUDE_WEEKLY = """\
  ⏺ Done. The refactor touches three files.

> run the whole suite again

  ⎿  You've hit your weekly limit · resets Dec 10 at 9am (Europe/Amsterdam)

╭──────────────────────────────────────────────────────────────╮
│ >                                                            │
╰──────────────────────────────────────────────────────────────╯
  ⏵⏵ accept edits on (shift+tab to cycle)
"""
CLAUDE_SESSION = CLAUDE_WEEKLY.replace("weekly limit · resets Dec 10 at 9am (Europe/Amsterdam)",
                                       "session limit · resets 3pm (Europe/Amsterdam)")
CODEX_LIMIT = """\
■ You've hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit
https://chatgpt.com/settings/usage to purchase more credits or try again at Dec 12th, 2026 3:42 PM.

› Ask Codex to do anything

  gpt-5.5 high · ~/code/app
"""


def window(slot, used, resets_at=NOW + 3600, as_of=NOW - 60, reset=False):
    return {"id": slot, "slot": slot, "used_percent": used, "resets_at": resets_at, "as_of": as_of, "reset": reset,
            "label": slot, "window_minutes": 300 if slot == "five_hour" else 10080}


def entry(agent, account, weekly=10, five_hour=10, **more):
    return {"agent": agent, "account": account, "title": account, "state": "ok", "windows": [
        window("five_hour", five_hour), window("weekly", weekly, NOW + 86400)], **more}


class DetectTests(unittest.TestCase):
    def test_claude_weekly_and_session_messages_name_their_window_and_reset(self):
        found = limit_switch.detect("claude", CLAUDE_WEEKLY)
        self.assertEqual((found["window"], found["label"]), ("weekly", "weekly limit"))
        self.assertEqual(found["resets_text"], "Dec 10 at 9am (Europe/Amsterdam)")
        found = limit_switch.detect("claude", CLAUDE_SESSION)
        self.assertEqual((found["window"], found["resets_text"]), ("five_hour", "3pm (Europe/Amsterdam)"))

    def test_other_claude_wordings(self):
        for text, window_name in (("You've hit your Opus limit · resets Dec 11", "weekly"),
                                  ("You’ve hit your 5-hour limit · resets 3pm", "five_hour"),
                                  ("5-hour limit reached ∙ resets 3pm", "five_hour"),
                                  ("Weekly limit reached ∙ resets Oct 9 at 10am", "weekly"),
                                  ("Opus weekly limit reached ∙ resets Oct 9 at 10am", "weekly"),
                                  ("Claude usage limit reached. Your limit will reset at 3pm (Europe/Amsterdam).", None),
                                  ("Usage limit reached · set to continue automatically at 3pm", None)):
            with self.subTest(text):
                found = limit_switch.detect("claude", f"hello\n  ⎿  {text}\n────────────\n❯ \n────────────\n")
                self.assertIsNotNone(found)
                self.assertEqual(found["window"], window_name)

    def test_codex_wraps_and_does_not_name_a_window(self):
        found = limit_switch.detect("codex", CODEX_LIMIT)
        self.assertEqual((found["window"], found["resets_text"]), (None, "Dec 12th, 2026 3:42 PM"))
        found = limit_switch.detect("codex", "■ You've reached your usage limit. Increase your limits to continue using codex.\n\n› \n")
        self.assertIsNotNone(found)

    def test_spend_caps_old_messages_and_other_agents_are_not_a_limit(self):
        for agent, text in (("claude", "You've hit your monthly spend limit · /usage-credits to raise it"),
                            ("claude", "You've hit your fast limit · resets in 5m"),
                            ("codex", "You hit your spend cap set by the owner of your workspace."),
                            ("claude", "I explained that you've hit your weekly limit earlier, nothing else."[3:]),
                            ("codex", CLAUDE_WEEKLY), ("claude", CODEX_LIMIT), ("shell", CLAUDE_WEEKLY)):
            with self.subTest(text):
                found = limit_switch.detect(agent, text if agent != "claude" or "hit your weekly" not in text
                                            else "no match here")
                self.assertIsNone(found)

    def test_a_message_the_conversation_moved_past_is_history(self):
        later = CLAUDE_WEEKLY.replace("\n╭", "\n  ⏺ Back on a new account.\n  ⏺ Reading files.\n  ⏺ Editing a.py\n"
                                      "  ⏺ Editing b.py\n  ⏺ Editing c.py\n╭", 1)
        self.assertIsNone(limit_switch.detect("claude", later))
        self.assertIsNotNone(limit_switch.detect("claude", CLAUDE_WEEKLY))

    def test_the_composer_text_is_never_read_as_the_message(self):
        typed = CLAUDE_WEEKLY.split("  ⎿")[0] + "╭────╮\n│ > You've hit your weekly limit │\n╰────╯\n"
        self.assertIsNone(limit_switch.detect("claude", typed))


class CorroborateTests(unittest.TestCase):
    def hit(self, window_name):
        return {"window": window_name, "label": "x", "resets_text": None}

    def test_a_used_up_reading_confirms_and_names_the_reset(self):
        found = limit_switch.corroborate(self.hit("weekly"), entry("claude", "a", weekly=100), NOW)
        self.assertEqual((found["corroborated"], found["window"], found["resets_at"]), (True, "weekly", NOW + 86400))

    def test_without_a_matching_reading_the_message_shows_but_is_not_confirmed(self):
        self.assertFalse(limit_switch.corroborate(self.hit("weekly"), entry("claude", "a", weekly=60), NOW)["corroborated"])
        self.assertFalse(limit_switch.corroborate(self.hit("weekly"), None, NOW)["corroborated"])

    def test_a_window_that_has_reset_means_the_message_is_old(self):
        old = entry("claude", "a", weekly=100)
        old["windows"][1]["resets_at"] = NOW - 5
        self.assertIsNone(limit_switch.corroborate(self.hit("weekly"), old, NOW))

    def test_codex_takes_its_window_from_the_readings(self):
        found = limit_switch.corroborate(self.hit(None), entry("codex", "b", five_hour=100), NOW)
        self.assertEqual((found["window"], found["corroborated"]), ("five_hour", True))
        both = limit_switch.corroborate(self.hit(None), entry("codex", "b", five_hour=100, weekly=100), NOW)
        self.assertEqual((both["window"], both["windows"]), ("weekly", ["five_hour", "weekly"]))
        flagged = limit_switch.corroborate(self.hit(None), entry("codex", "b", limit_reached=True), NOW)
        self.assertTrue(flagged["corroborated"])
        self.assertFalse(limit_switch.corroborate(self.hit(None), entry("codex", "b"), NOW)["corroborated"])

    def test_the_trigger_decides_which_limit_counts(self):
        weekly, session = {"windows": ["weekly"]}, {"windows": ["five_hour"]}
        self.assertEqual([limit_switch.trigger_matches(t, weekly) for t in ("weekly", "five_hour", "both")],
                         [True, False, True])
        self.assertEqual([limit_switch.trigger_matches(t, session) for t in ("weekly", "five_hour", "both")],
                         [False, True, True])


class ChooseTests(unittest.TestCase):
    setting = {"mode": "automatic", "trigger": "both", "to": [".claude-personal", ".claude-spare"]}
    key = "claude/.claude-work"

    def entries(self, **overrides):
        base = {".claude-work": entry("claude", ".claude-work", weekly=100),
                ".claude-personal": entry("claude", ".claude-personal"),
                ".claude-spare": entry("claude", ".claude-spare")}
        base.update(overrides)
        return list(base.values())

    def choose(self, entries=None, history=(), setting=None):
        return limit_switch.choose(self.key, setting or self.setting, entries or self.entries(), NOW, list(history))

    def test_the_first_listed_account_with_room_is_chosen(self):
        self.assertEqual(self.choose(), (".claude-personal", None))

    def test_an_exhausted_fallback_is_skipped_and_all_exhausted_is_reported(self):
        spent = entry("claude", ".claude-personal", five_hour=100)
        self.assertEqual(self.choose(self.entries(**{".claude-personal": spent})), (".claude-spare", None))
        both = self.entries(**{".claude-personal": spent, ".claude-spare": entry("claude", ".claude-spare", weekly=100)})
        chosen, reason = self.choose(both)
        self.assertIsNone(chosen)
        self.assertIn("reached its limit too", reason)

    def test_a_reset_limit_counts_as_room_again(self):
        reset = entry("claude", ".claude-personal", weekly=100)
        reset["windows"][1].update(reset=True)
        self.assertEqual(self.choose(self.entries(**{".claude-personal": reset})), (".claude-personal", None))

    def test_accounts_that_share_a_login_share_a_quota(self):
        shared = [entry("claude", ".claude-work", weekly=100, quota_group="claude-shared-1"),
                  entry("claude", ".claude-personal", quota_group="claude-shared-1"), entry("claude", ".claude-spare")]
        self.assertEqual(self.choose(shared), (".claude-spare", None))

    def test_cooldown_and_the_cap_stop_a_session_that_keeps_switching(self):
        recent = [{"at": NOW - 30, "kind": "switch", "from": ".claude-work", "to": ".claude-personal"}]
        self.assertIn("waiting", self.choose(history=recent)[1])
        old = [{"at": NOW - 3600 * index - 700, "kind": "switch", "from": "a", "to": "b"} for index in (3, 2, 1)]
        self.assertIn("several times", self.choose(history=old)[1])

    def test_it_never_loops_back_to_an_account_this_session_just_left(self):
        # Work -> Personal earlier today; now Personal is out. Work shows no room, so nothing is chosen.
        history = [{"at": NOW - 3000, "kind": "switch", "from": ".claude-work", "to": ".claude-personal"}]
        key = "claude/.claude-personal"
        setting = {"mode": "automatic", "trigger": "both", "to": [".claude-work"]}
        entries = [entry("claude", ".claude-personal", weekly=100), entry("claude", ".claude-work", weekly=100)]
        self.assertEqual(limit_switch.choose(key, setting, entries, NOW, history)[0], None)
        # With no reading at all for Work the host cannot tell that it recovered, so it does not go back either.
        self.assertEqual(limit_switch.choose(key, setting, [entries[0]], NOW, history)[0], None)
        # Only a reading that shows room lets it return.
        entries[1] = entry("claude", ".claude-work")
        self.assertEqual(limit_switch.choose(key, setting, entries, NOW, history)[0], ".claude-work")

    def test_a_signed_out_fallback_is_skipped(self):
        signed_out = {**entry("claude", ".claude-personal"), "state": "signed_out", "windows": []}
        self.assertEqual(self.choose(self.entries(**{".claude-personal": signed_out})), (".claude-spare", None))


def script(path, body):
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(0o755)


class SettingsTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-fallback-set-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.home = self.root / "home"
        for account in (".claude", ".claude-work", ".claude-personal"):
            (self.home / account).mkdir(parents=True)
            (self.home / account / ".claude.json").write_text(json.dumps({"oauthAccount": {"organizationName": account}}))
        (self.home / ".claude.json").write_text(json.dumps({"oauthAccount": {"organizationName": "default"}}))
        (self.home / ".codex-account1").mkdir()
        (self.home / ".codex-account1" / "auth.json").write_text("{}")
        (self.home / ".claude-signedout").mkdir()

    def test_valid_settings_are_normalised_and_off_is_not_kept(self):
        checked = limit_switch.validate({
            "claude/.claude-work": {"mode": "ask", "trigger": "weekly", "to": [".claude-personal", ".claude"]},
            "claude/.claude-personal": {"mode": "off"}}, self.home)
        self.assertEqual(checked, {"claude/.claude-work": {"mode": "ask", "trigger": "weekly",
                                                           "to": [".claude-personal", ".claude"]}})

    def test_bad_settings_are_refused(self):
        bad = [
            {"claude/.claude-work": {"mode": "ask", "to": [".claude-work"]}},
            {"claude/.claude-work": {"mode": "ask", "to": [".claude-personal", ".claude-personal"]}},
            {"claude/.claude-work": {"mode": "ask", "to": [".codex-account1"]}},
            {"claude/.claude-work": {"mode": "ask", "to": [".claude-signedout"]}},
            {"claude/.claude-work": {"mode": "ask", "to": []}},
            {"claude/.claude-work": {"mode": "sometimes", "to": [".claude"]}},
            {"claude/.claude-work": {"mode": "ask", "trigger": "monthly", "to": [".claude"]}},
            {"claude/.claude-nobody": {"mode": "ask", "to": [".claude"]}},
            {"claude/../.claude-work": {"mode": "ask", "to": [".claude"]}},
            {"claude/.claude-work": {"mode": "ask", "to": [".claude"], "extra": 1}},
            {"claude/.claude-work": "ask"}, [], "ask",
            {"codex/.codex-account1": {"mode": "ask", "to": [".claude-work"]}},
        ]
        for settings in bad:
            with self.subTest(settings), self.assertRaises(ValueError):
                limit_switch.validate(settings, self.home)

    def test_the_store_keeps_settings_and_a_dismissal_holds_until_the_reset(self):
        import sqlite3
        db = sqlite3.connect(self.root / "db.sqlite3")
        store = limit_switch.Store(db)
        self.assertEqual((store.settings(), store.active()), ({}, False))
        store.replace({"claude/.claude-work": {"mode": "automatic", "trigger": "weekly", "to": [".claude"]}})
        self.assertEqual((store.settings()["claude/.claude-work"]["mode"], store.active()), ("automatic", True))
        store.record("lineage", "dismiss", ".claude-work", window="weekly", resets_at=NOW + 7200, at=NOW)
        self.assertTrue(store.dismissed("lineage", ".claude-work", NOW + 7000))
        self.assertFalse(store.dismissed("lineage", ".claude-work", NOW + 7300))
        self.assertFalse(store.dismissed("other", ".claude-work", NOW + 10))
        store.replace({})
        self.assertEqual(store.settings(), {})


class CodexCopyTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-codex-copy-")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve() / "home"
        for account in (".codex", ".codex-account1"):
            (self.home / account).mkdir(parents=True)
        name = f"rollout-2026-12-05T10-11-12-{THREAD}.jsonl"
        self.source = self.home / ".codex" / "sessions" / "2026" / "12" / "05" / name
        self.source.parent.mkdir(parents=True)
        self.source.write_text("{}\n" * 3)
        self.target = self.home / ".codex-account1" / "sessions" / "2026" / "12" / "05" / name

    def test_the_rollout_lands_in_the_same_dated_folder_of_the_other_account(self):
        self.assertEqual(conversations.copy_codex_conversation(self.home, self.source, ".codex-account1"), self.target)
        self.assertEqual(self.target.read_text(), "{}\n" * 3)
        self.assertEqual(oct(self.target.stat().st_mode & 0o777), "0o600")
        self.assertTrue(self.source.exists())

    def test_a_newer_and_larger_copy_is_never_overwritten(self):
        self.target.parent.mkdir(parents=True)
        self.target.write_text("{}\n" * 10)
        os.utime(self.source, (500, 500))
        os.utime(self.target, (2000, 2000))
        conversations.copy_codex_conversation(self.home, self.source, ".codex-account1")
        self.assertEqual(self.target.read_text(), "{}\n" * 10)

    def test_refusals(self):
        for account in (".codex", ".codex-missing", "../.codex-account1"):
            with self.subTest(account), self.assertRaises(conversations.CopyRefused):
                conversations.copy_codex_conversation(self.home, self.source, account)
        self.target.parent.parent.parent.mkdir(parents=True)
        elsewhere = self.home / "elsewhere"
        elsewhere.mkdir()
        self.target.parent.parent.symlink_to(elsewhere)
        with self.assertRaises(conversations.CopyRefused):
            conversations.copy_codex_conversation(self.home, self.source, ".codex-account1")
        self.assertEqual(list(elsewhere.iterdir()), [])


@unittest.skipUnless(shutil.which("tmux"), "tmux is required")
class SwitchTests(unittest.IsolatedAsyncioTestCase):
    boot = "boot-1"
    mac = Device("Mac", True, projects=frozenset({"website"}))

    async def asyncSetUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-limit-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.home = self.root / "home"
        for account in (".claude-work", ".claude-personal", ".claude-spare"):
            (self.home / account).mkdir(parents=True)
            (self.home / account / ".claude.json").write_text(
                json.dumps({"oauthAccount": {"organizationName": account, "accountUuid": account}}))
        for account in (".codex-account1", ".codex-account2"):
            (self.home / account).mkdir()
            (self.home / account / "auth.json").write_text("{}")
        self.project = self.root / "project"
        self.project.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        script(self.bin / "claude", "exit 0\n")
        script(self.bin / "codex", "exit 0\n")
        for patcher in (patch.object(agent_launch, "login_shell", return_value="/bin/zsh"),
                        patch.object(new_sessions, "tool_search_path", return_value=f"{self.bin}:/usr/bin:/bin")):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.launched = []

        async def launch(sessions, identity, project_id, project, title, login, command, note=None):
            self.launched.append({"title": title, "command": command, "directory": project.directory})
            return sessions.record(identity, "created", session={"id": "$99", "name": title})

        launcher = patch.object(NewSessions, "launch", launch)
        launcher.start()
        self.addCleanup(launcher.stop)
        self.socket = str(self.root / "tmux.sock")
        self.addCleanup(lambda: subprocess.run(["tmux", "-S", self.socket, "kill-server"], capture_output=True))
        # What the fake pane shows, what the agent reports, and the usage readings the host reads.
        self.screen, self.state, self.agent = CLAUDE_WEEKLY, "idle", "claude"
        self.thread_home = None
        self.entries = [entry("claude", ".claude-work", weekly=100), entry("claude", ".claude-personal"),
                        entry("claude", ".claude-spare"),
                        entry("codex", ".codex-account1", weekly=100), entry("codex", ".codex-account2")]
        self.path = self.conversation(".claude-work")
        self.credentials = {
            "a" * 32: self.mac, "b" * 32: Device("Viewer", False, projects=frozenset({"website"})),
            "d" * 32: Device("Admin", True, manage_host=True, projects=frozenset({"website"})),
            "c" * 32: Device("Closer", True, restart=True, projects=frozenset({"website"})),
        }
        self.host = Host(Tmux("tmux", {"project": self.socket}), self.credentials, boot_id=self.boot,
                         restart_db=self.root / "restarts.sqlite3",
                         projects={"website": Project("Website", self.project, "project")})
        self.sessions = self.host.new_sessions
        self.sessions.home = self.home
        self.engine = self.host.limit_switching
        self.engine.settle = self.engine.idle = 0
        sessions = Tmux.sessions

        async def listed(tmux, socket, *, read_activity=False):
            found = await sessions(tmux, socket, read_activity=read_activity)
            result = []
            for item in found:
                if not read_activity or not item.backend_name.startswith("gitkittie-"):
                    result.append(item)
                    continue
                conversation = (THREAD, self.home / ".codex-account1") if self.agent == "codex" else None
                result.append(replace(item, agent_name=self.agent, agent_state=self.state, codex_conversation=conversation,
                                      limit_hit=limit_switch.detect(self.agent, self.screen)))
            return result

        async def screen(engine, session):
            return self.screen

        for patcher in (patch.object(Tmux, "sessions", listed),
                        patch.object(Host, "conversation_file", lambda host, session, *fields: self.path),
                        patch.object(limit_switch_host.LimitSwitching, "read_screen", screen),
                        patch.object(limit_switch_host.LimitSwitching, "entries", lambda engine: [dict(e) for e in self.entries]),
                        patch.object(limit_switch_host.time, "time", lambda: NOW)):
            patcher.start()
            self.addCleanup(patcher.stop)
        # The recorded readings are dated NOW; the session history uses the real clock otherwise.
        self.client = TestClient(TestServer(create_app(self.host)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    def conversation(self, account):
        path = self.home / account / "projects" / conversations.project_slug(self.project) / f"{SESSION}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("{}\n" * 2)
        return path

    def rollout(self):
        path = self.home / ".codex-account1" / "sessions" / "2026" / "12" / "05" / f"rollout-2026-12-05T10-11-12-{THREAD}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("{}\n" * 2)
        return path

    def configure(self, mode="automatic", trigger="weekly", account="claude/.claude-work", to=(".claude-personal", ".claude-spare")):
        self.engine.store.replace({account: {"mode": mode, "trigger": trigger, "to": list(to)}})

    async def start(self, tool="claude", agent=None):
        identity = uuid4().hex
        name = f"gitkittie-{identity}"
        subprocess.run(["tmux", "-S", self.socket, "new-session", "-d", "-s", name, "-c", str(self.project), "sleep", "600"],
                       check=True)
        subprocess.run(["tmux", "-S", self.socket, "set-option", "-t", name, "@gitkittie_label", "Refactor",
                        ";", "set-option", "-t", name, "@gitkittie_project", "website"], check=True)
        agent = agent or json.dumps({"tool": tool, "model": "sonnet" if tool == "claude" else "gpt-5.5",
                                     "permissions": "plan" if tool == "claude" else "auto",
                                     "account": ".claude-work" if tool == "claude" else ".codex-account1"})
        with self.sessions.db:
            self.sessions.db.execute("""
                INSERT INTO new_sessions(id, owner, project, socket, label, result, agent, last_live_boot,
                                         claude_session, claude_account, launch_directory, codex_thread, codex_home)
                VALUES (?, 'Mac', 'website', 'project', 'Refactor', '{"state": "created"}', ?, ?, ?, ?, ?, ?, ?)
            """, (identity, agent, self.boot, SESSION if tool == "claude" else None,
                  ".claude-work" if tool == "claude" else None, str(self.project),
                  THREAD if tool == "codex" else None,
                  str(self.home / ".codex-account1") if tool == "codex" else None))
        return name

    def alive(self):
        result = subprocess.run(["tmux", "-S", self.socket, "list-sessions", "-F", "#{session_name}"],
                                capture_output=True, text=True)
        return result.stdout.split()

    async def inventory(self):
        async with self.client.get("/v1/sessions", headers={"Authorization": f"Bearer {'a' * 32}"}) as response:
            return {item["backend_name"]: item for item in (await response.json())["sessions"]}

    async def answer(self, name, action="switch", token="a", **extra):
        item = (await self.inventory())[name]
        body = {"socket": "project", "id": item["id"], "generation": item["generation"], "action": action, **extra}
        async with self.client.post("/v1/session-limit-switch", json=body,
                                    headers={"Authorization": f"Bearer {token * 32}"}) as response:
            text = await response.text()
            return response.status, json.loads(text) if response.content_type == "application/json" else text

    # ---- Settings -----------------------------------------------------------------------------------------

    async def test_only_a_host_administrator_may_set_fallbacks_and_they_are_validated(self):
        body = {"account_fallbacks": {"claude/.claude-work": {"mode": "ask", "trigger": "both", "to": [".claude-personal"]}}}
        route = "/v1/host-settings"
        for token, status in (("a", 403), ("b", 403)):
            async with self.client.post(route, json=body, headers={"Authorization": f"Bearer {token * 32}"}) as response:
                self.assertEqual(response.status, status)
        self.assertEqual(self.engine.store.settings(), {})
        wrong = {"account_fallbacks": {"claude/.claude-work": {"mode": "ask", "to": [".codex-account1"]}}}
        async with self.client.post(route, json=wrong, headers={"Authorization": f"Bearer {'d' * 32}"}) as response:
            self.assertEqual(response.status, 400)
        async with self.client.post(route, json=body, headers={"Authorization": f"Bearer {'d' * 32}"}) as response:
            self.assertEqual(response.status, 200, await response.text())
            self.assertEqual((await response.json())["account_fallbacks"], body["account_fallbacks"])
        async with self.client.get("/v1/sessions", headers={"Authorization": f"Bearer {'a' * 32}"}) as response:
            self.assertEqual((await response.json())["account_fallbacks"], body["account_fallbacks"])
        # A change survives a new host on the same database.
        self.assertEqual(limit_switch.Store(self.sessions.db).settings(), body["account_fallbacks"])
        async with self.client.post(route, json={"account_fallbacks": {}},
                                    headers={"Authorization": f"Bearer {'d' * 32}"}) as response:
            self.assertEqual(response.status, 200)
        self.assertEqual(self.engine.store.settings(), {})

    async def test_one_account_changes_without_touching_the_others_and_the_usage_report_carries_it(self):
        route, admin = "/v1/host-settings", {"Authorization": f"Bearer {'d' * 32}"}
        first = {"account_fallback": {"key": "claude/.claude-work", "mode": "ask", "trigger": "weekly", "to": [".claude-personal"]}}
        second = {"account_fallback": {"key": "codex/.codex-account1", "mode": "automatic", "trigger": "both",
                                       "to": [".codex-account2"]}}
        for body in (first, second):
            async with self.client.post(route, json=body, headers=admin) as response:
                self.assertEqual(response.status, 200, await response.text())
        self.assertEqual(sorted(self.engine.store.settings()), ["claude/.claude-work", "codex/.codex-account1"])
        off = {"account_fallback": {"key": "claude/.claude-work", "mode": "off"}}
        async with self.client.post(route, json=off, headers=admin) as response:
            self.assertEqual(list((await response.json())["account_fallbacks"]), ["codex/.codex-account1"])
        bad = {"account_fallback": {"key": "claude/.claude-work", "mode": "ask", "to": [".codex-account2"]}}
        async with self.client.post(route, json=bad, headers=admin) as response:
            self.assertEqual(response.status, 400)
        async with self.client.post(route, json={**first, "account_fallbacks": {}}, headers=admin) as response:
            self.assertEqual(response.status, 400)
        # The usage report names the setting beside the account, for the panel's details.
        with patch.object(new_sessions.NewSessions, "agent_usage", lambda sessions, device, hidden=(): [dict(e) for e in self.entries]):
            async with self.client.get("/v1/agent-usage", headers={"Authorization": f"Bearer {'a' * 32}"}) as response:
                accounts = {item["account"]: item for item in (await response.json())["accounts"]}
        self.assertEqual(accounts[".codex-account1"]["fallback"]["to"], [".codex-account2"])
        self.assertEqual(accounts[".codex-account1"]["fallback"]["to_titles"], ["Codex Account2"])
        self.assertNotIn("fallback", accounts[".claude-work"])

    # ---- Detection ----------------------------------------------------------------------------------------

    async def test_the_inventory_reports_the_limit_with_its_window_and_reset(self):
        name = await self.start()
        listed = (await self.inventory())[name]
        self.assertEqual(listed["limit_hit"]["window"], "weekly")
        self.assertEqual(listed["limit_hit"]["resets_at"], NOW + 86400)
        self.assertEqual((listed["limit_hit"]["corroborated"], listed["limit_hit"]["account"]), (True, ".claude-work"))
        self.assertNotIn("limit_switch", listed)

    async def test_a_message_the_readings_do_not_support_is_not_acted_on(self):
        self.entries[0] = entry("claude", ".claude-work", weekly=40)
        self.configure("automatic")
        name = await self.start()
        listed = (await self.inventory())[name]
        self.assertFalse(listed["limit_hit"]["corroborated"])
        self.assertEqual(listed["limit_switch"]["state"], "blocked")
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_a_screen_without_the_message_has_no_limit_hit(self):
        self.screen = "╭──╮\n│ > │\n╰──╯\n"
        name = await self.start()
        self.assertNotIn("limit_hit", (await self.inventory())[name])

    # ---- Ask ----------------------------------------------------------------------------------------------

    async def test_ask_offers_the_switch_and_does_nothing_until_it_is_accepted(self):
        self.configure("ask")
        name = await self.start()
        listed = (await self.inventory())[name]
        self.assertEqual({key: listed["limit_switch"][key] for key in ("state", "mode", "from", "to", "to_title")},
                         {"state": "offer", "mode": "ask", "from": ".claude-work", "to": ".claude-personal",
                          "to_title": "Claude Personal"})
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.assertEqual((self.launched, self.alive()), ([], [name]))

        status, body = await self.answer(name, "switch")
        self.assertEqual(status, 200, body)
        self.assertEqual((body["from"], body["to"], body["closed"]), (".claude-work", ".claude-personal", True))
        # The conversation was copied, the old session closed and the new one resumes the same id with the same model.
        target = self.home / ".claude-personal" / "projects" / conversations.project_slug(self.project) / f"{SESSION}.jsonl"
        self.assertEqual(target.read_text(), "{}\n" * 2)
        self.assertTrue(self.path.exists())
        self.assertEqual(self.launched[0]["command"][4],
                         f"env CLAUDE_CONFIG_DIR={self.home / '.claude-personal'} claude --resume {SESSION} "
                         "--model sonnet --permission-mode plan; exec /bin/zsh -l")
        self.assertEqual((self.launched[0]["title"], self.launched[0]["directory"]), ("Refactor", self.project))
        self.assertNotIn(name, self.alive())
        # The new session replaces the old one in its restore chain, so the sidebar keeps its place.
        replacement = self.sessions.db.execute("SELECT id, replaces, claude_account FROM new_sessions WHERE replaces = ?",
                                               (name.removeprefix("gitkittie-"),)).fetchone()
        self.assertEqual(replacement[1:], (name.removeprefix("gitkittie-"), ".claude-personal"))
        self.assertEqual(self.sessions.lineages([f"gitkittie-{replacement[0]}"])[f"gitkittie-{replacement[0]}"],
                         name.removeprefix("gitkittie-"))
        recent = self.engine.store.recent_switch(name.removeprefix("gitkittie-"), NOW)
        self.assertEqual((recent["from"], recent["to"], recent["window"]), (".claude-work", ".claude-personal", "weekly"))

    async def test_not_now_holds_until_the_limit_resets(self):
        self.configure("ask")
        name = await self.start()
        status, body = await self.answer(name, "dismiss")
        self.assertEqual((status, body), (200, {"dismissed": True}))
        self.assertEqual((await self.inventory())[name]["limit_switch"]["state"], "dismissed")
        status, _ = await self.answer(name, "switch")
        self.assertEqual(status, 409)
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_a_view_only_device_cannot_answer_and_a_busy_agent_is_never_switched(self):
        self.configure("ask")
        name = await self.start()
        self.assertEqual((await self.answer(name, "switch", token="b"))[0], 403)
        self.state = "running"
        status, body = await self.answer(name, "switch")
        self.assertEqual((status, body), (409, "The agent is working. Wait until it is idle."))
        self.state = "idle"
        self.screen = CLAUDE_WEEKLY.replace("╭", "✻ Pondering… (12s · esc to interrupt)\n╭", 1)
        self.assertEqual((await self.answer(name, "switch"))[0], 409)
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_an_unlisted_target_and_a_trigger_that_does_not_match_are_refused(self):
        self.configure("ask", trigger="five_hour")
        name = await self.start()
        self.assertNotIn("limit_switch", (await self.inventory())[name])
        self.assertEqual((await self.answer(name, "switch"))[0], 409)
        self.configure("ask", trigger="both")
        self.assertEqual((await self.answer(name, "switch", to=".claude"))[0], 409)
        self.assertEqual(self.launched, [])

    # ---- Automatic ----------------------------------------------------------------------------------------

    async def test_automatic_switches_by_itself_once_the_message_has_settled(self):
        self.configure("automatic", trigger="both")
        name = await self.start()
        self.engine.settle = 3600
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.assertEqual(self.launched, [])
        self.engine.settle = 0
        results = await self.engine.step(now=NOW)
        self.assertEqual([(item["from"], item["to"]) for item in results], [(".claude-work", ".claude-personal")])
        self.assertEqual(len(self.launched), 1)
        self.assertIn(f"CLAUDE_CONFIG_DIR={self.home / '.claude-personal'}", self.launched[0]["command"][4])
        self.assertNotIn(name, self.alive())

    async def test_automatic_skips_an_exhausted_fallback(self):
        self.configure("automatic")
        self.entries[1] = entry("claude", ".claude-personal", weekly=100)
        await self.start()
        results = await self.engine.step(now=NOW)
        self.assertEqual(results[0]["to"], ".claude-spare")

    async def test_automatic_does_nothing_when_every_fallback_is_exhausted_or_off(self):
        self.configure("automatic", to=(".claude-personal",))
        self.entries[1] = entry("claude", ".claude-personal", five_hour=100)
        name = await self.start()
        listed = (await self.inventory())[name]
        self.assertEqual(listed["limit_switch"]["state"], "blocked")
        self.assertIn("reached its limit too", listed["limit_switch"]["reason"])
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.configure("off")
        self.engine.store.replace({})
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_automatic_never_bounces_between_two_exhausted_accounts(self):
        # Work is out and switches to Personal; the new session then hits Personal's limit, and Work shows none left.
        self.configure("automatic", to=(".claude-personal",))
        self.engine.store.replace({"claude/.claude-work": {"mode": "automatic", "trigger": "weekly", "to": [".claude-personal"]},
                                   "claude/.claude-personal": {"mode": "automatic", "trigger": "weekly", "to": [".claude-work"]}})
        name = await self.start()
        self.assertEqual(len(await self.engine.step(now=NOW)), 1)
        # The restored session runs on Personal now; it shows the weekly message there as well.
        row = self.sessions.db.execute("SELECT id FROM new_sessions WHERE replaces = ?",
                                       (name.removeprefix("gitkittie-"),)).fetchone()
        self.assertIsNotNone(row)
        self.entries[1] = entry("claude", ".claude-personal", weekly=100)
        newer = await self.start()
        with self.sessions.db:
            self.sessions.db.execute("UPDATE new_sessions SET claude_account = '.claude-personal', replaces = ? WHERE id = ?",
                                     (name.removeprefix("gitkittie-"), newer.removeprefix("gitkittie-")))
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.assertEqual(len(self.launched), 1)

    async def test_a_failed_copy_leaves_the_session_alone(self):
        self.configure("automatic")
        name = await self.start()
        target_dir = self.home / ".claude-personal" / "projects"
        target_dir.parent.mkdir(exist_ok=True)
        elsewhere = self.root / "elsewhere"
        elsewhere.mkdir()
        target_dir.symlink_to(elsewhere)
        results = await self.engine.step(now=NOW)
        self.assertIn("error", results[0])
        self.assertEqual((self.launched, self.alive(), list(elsewhere.iterdir())), ([], [name], []))
        # The failure counts for the cooldown, so the next look does not retry at once.
        self.assertEqual(self.engine.store.history(name.removeprefix("gitkittie-"), NOW)[0]["kind"], "failed")

    async def test_a_plain_session_that_terminal_did_not_start_is_reported_but_never_switched(self):
        self.configure("automatic")
        name = "plain"
        subprocess.run(["tmux", "-S", self.socket, "new-session", "-d", "-s", name, "sleep", "600"], check=True)
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.assertEqual(self.alive(), [name])

    # ---- Codex --------------------------------------------------------------------------------------------

    async def test_codex_continues_on_the_other_account_with_its_model_and_permissions(self):
        self.agent, self.screen = "codex", CODEX_LIMIT
        self.path = self.rollout()
        self.configure("automatic", account="codex/.codex-account1", to=(".codex-account2",))
        name = await self.start("codex")
        listed = (await self.inventory())[name]
        self.assertEqual((listed["limit_hit"]["window"], listed["limit_hit"]["account"]), ("weekly", ".codex-account1"))
        results = await self.engine.step(now=NOW)
        self.assertEqual([(item["from"], item["to"]) for item in results], [(".codex-account1", ".codex-account2")])
        copied = self.home / ".codex-account2" / "sessions" / "2026" / "12" / "05" / self.path.name
        self.assertEqual(copied.read_text(), "{}\n" * 2)
        command = self.launched[0]["command"]
        self.assertIn(str(self.home / ".codex-account2"), command)
        self.assertEqual(command[command.index(THREAD) + 2:], ["--model", "gpt-5.5", *agent_launch.AGENTS["codex"].permissions["auto"]])
        self.assertNotIn(name, self.alive())
        row = self.sessions.db.execute("SELECT codex_home, codex_thread FROM new_sessions WHERE replaces = ?",
                                       (name.removeprefix("gitkittie-"),)).fetchone()
        self.assertEqual(row, (str(self.home / ".codex-account2"), THREAD))

    # ---- Switching on demand --------------------------------------------------------------------------------

    IDLE = CLAUDE_WEEKLY.split("  ⎿")[0] + "\n╭──────────────╮\n│ >            │\n╰──────────────╯\n"

    async def test_an_idle_session_switches_on_demand_without_a_limit_and_keeps_everything(self):
        self.screen = self.IDLE
        name = await self.start()
        self.assertIsNone((await self.inventory())[name].get("limit_hit"))
        status, body = await self.answer(name, "account", to=".claude-personal")
        self.assertEqual(status, 200, body)
        self.assertEqual((body["from"], body["to"], body["closed"], body["shared_login"]),
                         (".claude-work", ".claude-personal", True, False))
        self.assertEqual((body["from_title"], body["to_title"]), ("Claude Work", "Claude Personal"))
        target = self.home / ".claude-personal" / "projects" / conversations.project_slug(self.project) / f"{SESSION}.jsonl"
        self.assertEqual(target.read_text(), "{}\n" * 2)
        self.assertEqual(self.launched[0]["command"][4],
                         f"env CLAUDE_CONFIG_DIR={self.home / '.claude-personal'} claude --resume {SESSION} "
                         "--model sonnet --permission-mode plan; exec /bin/zsh -l")
        self.assertEqual((self.launched[0]["title"], self.launched[0]["directory"]), ("Refactor", self.project))
        self.assertNotIn(name, self.alive())
        lineage = name.removeprefix("gitkittie-")
        recent = self.engine.store.recent_switch(lineage, NOW)
        self.assertEqual((recent["from"], recent["to"], recent["window"], recent["message"]),
                         (".claude-work", ".claude-personal", None, "manual"))
        # The replacement stays in the restore chain, so the sidebar keeps its place.
        replacement = self.sessions.db.execute("SELECT replaces, claude_account FROM new_sessions WHERE replaces = ?",
                                               (lineage,)).fetchone()
        self.assertEqual(replacement, (lineage, ".claude-personal"))

    async def test_a_switch_ends_the_attachments_of_the_replaced_session_for_every_device(self):
        self.screen = self.IDLE
        name = await self.start()
        item = (await self.inventory())[name]
        params = {"socket": "project", "id": item["id"], "generation": item["generation"], "columns": "80", "rows": "24"}
        phones = []
        for token in ("a", "b"):
            phone = await self.client.ws_connect("/v1/attach", params=params, headers={"Authorization": f"Bearer {token * 32}"})
            self.addAsyncCleanup(phone.close)
            phones.append(phone)
            await phone.receive_json(timeout=5)
        key = ("project", item["id"], item["generation"])
        self.assertEqual(len(self.host.viewers[key]), 2)
        # A device is always reading, as the apps do: a close is only complete once the peer answers it.
        readers = [asyncio.create_task(self.wait_closed(phone)) for phone in phones]
        status, body = await self.answer(name, "account", to=".claude-personal")
        self.assertEqual(status, 200, body)
        for phone, reader in zip(phones, readers):
            # The host closes the attachment itself, saying why, so no device keeps showing a dead screen.
            code = await asyncio.wait_for(reader, timeout=5)
            self.assertEqual(code, (WSCloseCode.GOING_AWAY, "session-replaced"))
        self.assertNotIn(key, self.host.viewers)

    async def wait_closed(self, peer):
        while True:
            message = await peer.receive()
            if message.type == WSMsgType.CLOSE:
                return message.data, message.extra
            if message.type in (WSMsgType.CLOSING, WSMsgType.CLOSED):
                return peer.close_code, None

    async def test_a_manual_switch_needs_no_fallback_setting_and_works_at_a_limit_message_too(self):
        name = await self.start()
        self.assertEqual(self.engine.store.settings(), {})
        status, body = await self.answer(name, "account", to=".claude-spare")
        self.assertEqual((status, body["to"]), (200, ".claude-spare"), body)
        self.assertEqual(self.engine.store.recent_switch(name.removeprefix("gitkittie-"), NOW)["window"], "weekly")

    async def test_accounts_sharing_one_login_are_allowed_but_flagged(self):
        self.screen = self.IDLE
        self.entries[0]["quota_group"] = self.entries[1]["quota_group"] = "claude-shared-1"
        name = await self.start()
        status, body = await self.answer(name, "account", to=".claude-personal")
        self.assertEqual((status, body["shared_login"]), (200, True), body)

    async def test_a_busy_agent_is_not_switched_on_demand_but_queued(self):
        self.screen = self.IDLE
        name = await self.start()
        self.state = "running"
        status, body = await self.answer(name, "account", to=".claude-personal")
        self.assertEqual((status, body["queued"]), (200, True))
        self.state = "idle"
        self.screen = self.IDLE.replace("╭", "✻ Pondering… (12s · esc to interrupt)\n╭", 1)
        self.assertEqual((await self.answer(name, "account", to=".claude-spare"))[1]["queued"], True)
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_the_same_an_unknown_and_a_signed_out_account_are_refused(self):
        self.screen = self.IDLE
        name = await self.start()
        self.assertEqual(await self.answer(name, "account", to=".claude-work"),
                         (409, "The session already runs on that account."))
        self.assertEqual(await self.answer(name, "account", to=".claude-nobody"),
                         (409, "That account is not signed in on this host."))
        (self.home / ".claude-spare" / ".claude.json").unlink()
        self.assertEqual((await self.answer(name, "account", to=".claude-spare"))[0], 409)
        # An account of another agent is not an account of this one.
        self.assertEqual((await self.answer(name, "account", to=".codex-account2"))[0], 409)
        self.assertEqual((await self.answer(name, "account"))[0], 400)
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_a_view_only_device_cannot_switch_on_demand(self):
        self.screen = self.IDLE
        name = await self.start()
        self.assertEqual((await self.answer(name, "account", token="b", to=".claude-personal"))[0], 403)
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_a_session_terminal_did_not_start_is_refused_with_the_reason(self):
        self.screen = self.IDLE
        subprocess.run(["tmux", "-S", self.socket, "new-session", "-d", "-s", "plain", "sleep", "600"], check=True)
        status, body = await self.answer("plain", "account", to=".claude-personal")
        self.assertEqual((status, body), (409, "Only agent sessions started by GitKittie Terminal can switch account."))
        self.assertEqual((self.launched, self.alive()), ([], ["plain"]))

    async def test_codex_switches_on_demand_and_the_inventory_names_its_account(self):
        self.agent, self.screen = "codex", "\n› Ask Codex to do anything\n\n  gpt-5.5 high · ~/code/app\n"
        self.path = self.rollout()
        name = await self.start("codex")
        self.assertEqual((await self.inventory())[name]["account"], ".codex-account1")
        status, body = await self.answer(name, "account", to=".codex-account2")
        self.assertEqual((status, body["from"], body["to"]), (200, ".codex-account1", ".codex-account2"), body)
        copied = self.home / ".codex-account2" / "sessions" / "2026" / "12" / "05" / self.path.name
        self.assertTrue(copied.exists())
        self.assertNotIn(name, self.alive())

    async def test_the_inventory_says_whether_a_device_may_switch_accounts(self):
        for token, expected in (("a", True), ("b", False)):
            async with self.client.get("/v1/sessions", headers={"Authorization": f"Bearer {token * 32}"}) as response:
                self.assertIs((await response.json())["account_switch"], expected)

    # ---- Queued while the agent is working ---------------------------------------------------------------

    TYPED = IDLE.replace("│ >            │", "│ > fix the tests │")

    async def queued(self, name, to=".claude-personal"):
        self.screen, self.state = self.IDLE, "running"
        status, body = await self.answer(name, "account", to=to)
        self.assertEqual(status, 200, body)
        return body

    async def test_a_busy_agent_queues_the_switch_and_the_inventory_shows_it(self):
        name = await self.start()
        body = await self.queued(name)
        self.assertIs(body["queued"], True)
        self.assertEqual(body["pending_account_switch"],
                         {"to": ".claude-personal", "to_title": "Claude Personal", "queued_at": NOW})
        self.assertEqual((await self.inventory())[name]["pending_account_switch"], body["pending_account_switch"])
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_other_refusals_still_apply_while_busy(self):
        name = await self.start()
        self.screen, self.state = self.IDLE, "running"
        self.assertEqual((await self.answer(name, "account", to=".claude-work"))[0], 409)
        self.assertEqual((await self.answer(name, "account", to=".claude-nobody"))[0], 409)
        self.assertEqual((await self.answer(name, "account", token="b", to=".claude-spare"))[0], 403)
        self.assertEqual((await self.answer(name, "cancel_account", token="b"))[0], 403)
        self.assertEqual(self.engine.store.all_pending(), {})

    async def test_choosing_another_account_replaces_the_queued_one_and_cancel_removes_it(self):
        name = await self.start()
        await self.queued(name, ".claude-personal")
        await self.queued(name, ".claude-spare")
        self.assertEqual([item["to"] for item in self.engine.store.all_pending().values()], [".claude-spare"])
        self.assertEqual((await self.answer(name, "cancel_account"))[1], {"cancelled": True})
        self.assertNotIn("pending_account_switch", (await self.inventory())[name])
        self.assertEqual((await self.answer(name, "cancel_account"))[1], {"cancelled": False})
        self.state = "idle"
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.assertEqual((self.launched, self.alive()), ([], [name]))

    async def test_it_is_performed_once_the_agent_is_idle_and_never_resends_a_prompt(self):
        name = await self.start()
        await self.queued(name)
        self.engine.idle = 3600
        self.assertEqual(await self.engine.step(now=NOW), [])  # still working
        self.state = "idle"
        self.assertEqual(await self.engine.step(now=NOW), [])  # idle, but not for long enough
        self.engine.idle = 0
        results = await self.engine.step(now=NOW)
        self.assertEqual([(item["from"], item["to"]) for item in results], [(".claude-work", ".claude-personal")])
        self.assertEqual(len(self.launched), 1)
        self.assertNotIn("run the whole suite", " ".join(self.launched[0]["command"]))
        self.assertNotIn(name, self.alive())
        self.assertEqual(self.engine.store.all_pending(), {})
        recent = self.engine.store.recent_switch(name.removeprefix("gitkittie-"), NOW)
        self.assertEqual((recent["to"], recent["message"]), (".claude-personal", "queued"))
        self.assertEqual(await self.engine.step(now=NOW), [])

    async def test_a_draft_in_the_composer_makes_it_wait(self):
        name = await self.start()
        await self.queued(name)
        self.state, self.screen = "idle", self.TYPED
        self.assertEqual(await self.engine.step(now=NOW), [])
        self.assertEqual((self.launched, self.alive()), ([], [name]))
        self.screen = self.IDLE
        self.assertEqual(len(await self.engine.step(now=NOW)), 1)
        self.assertNotIn(name, self.alive())

    async def test_a_queued_switch_is_kept_across_a_host_restart(self):
        name = await self.start()
        await self.queued(name)
        again = limit_switch.Store(self.host.restarts.db)
        self.assertEqual([item["to"] for item in again.all_pending().values()], [".claude-personal"])

    async def test_closing_the_session_drops_the_queued_switch(self):
        name = await self.start()
        await self.queued(name)
        item = (await self.inventory())[name]
        query = f"socket=project&id={item['id']}&generation={item['generation']}"
        async with self.client.post(f"/v1/session-close?{query}", headers={"Authorization": f"Bearer {'c' * 32}"}) as response:
            self.assertEqual(response.status, 200)
        self.assertEqual(self.engine.store.all_pending(), {})

    async def test_a_session_that_is_gone_drops_its_queued_switch(self):
        name = await self.start()
        await self.queued(name)
        subprocess.run(["tmux", "-S", self.socket, "kill-session", "-t", name], check=True)
        subprocess.run(["tmux", "-S", self.socket, "new-session", "-d", "-s", "other", "sleep", "600"], check=True)
        await self.engine.step(now=NOW)
        self.assertEqual(self.engine.store.all_pending(), {})

    async def test_the_queued_target_wins_over_the_fallback_order_at_a_limit(self):
        self.configure("ask", trigger="both")
        name = await self.start()
        self.assertEqual((await self.inventory())[name]["limit_switch"]["to"], ".claude-personal")
        self.state = "running"
        self.screen = CLAUDE_WEEKLY
        self.assertEqual((await self.answer(name, "account", to=".claude-spare"))[1]["queued"], True)
        self.assertEqual((await self.inventory())[name]["limit_switch"]["to"], ".claude-spare")
        # Without room on the queued account the fallback order applies again.
        self.entries[2] = entry("claude", ".claude-spare", weekly=100)
        self.assertEqual((await self.inventory())[name]["limit_switch"]["to"], ".claude-personal")

    async def test_a_queued_switch_is_not_held_back_by_the_cooldown(self):
        name = await self.start()
        lineage = name.removeprefix("gitkittie-")
        self.engine.store.record(lineage, "switch", ".claude-personal", ".claude-work", None, at=NOW - 10)
        await self.queued(name, ".claude-spare")
        self.state = "idle"
        self.engine.idle = 0
        self.assertEqual(len(await self.engine.step(now=NOW)), 1)


class DraftTests(unittest.TestCase):
    def test_the_composer_is_read_for_a_draft(self):
        idle = SwitchTests.IDLE
        self.assertFalse(limit_switch.composer_has_draft("claude", idle))
        self.assertTrue(limit_switch.composer_has_draft("claude", idle.replace("│ >            │", "│ > hello      │")))
        self.assertTrue(limit_switch.composer_has_draft("claude", "no box here"))
        self.assertFalse(limit_switch.composer_has_draft("codex", CODEX_LIMIT))
        self.assertTrue(limit_switch.composer_has_draft("codex", CODEX_LIMIT.replace("Ask Codex to do anything", "hello")))


if __name__ == "__main__":
    unittest.main()


OWNERSHIP_SCREEN = """\
\x1b[38;5;208m  This session belongs to another account\x1b[0m

  Started as    another account
  Logged in as  person@example.org

  \x1b[1m❯ Exit Claude Code\x1b[0m
    Change login
    Copy to person@example.org and continue


  enter to confirm · esc to exit
"""


CONFIRM_SCREEN = """\
  Copy this session to person@example.org?

  Continuing this conversation in a new account shares its history, including
  the files that Claude read, with that account.

    Continue
  \x1b[1m❯ Go Back\x1b[0m

  enter to confirm · esc to cancel
"""

CONTINUED_SCREEN = """\
  This session belongs to another account
──────────────────────── Branched session (Branch) ─
❯ 
────────────────────────────────────────────────────
  ⏵⏵ auto mode on (shift+tab to cycle)
"""


class OwnershipQuestionTests(unittest.TestCase):
    def test_confirms_the_copy(self):
        self.assertEqual(limit_switch.ownership_keys(CONFIRM_SCREEN), ["Up", "Enter"])

    def test_a_continued_session_needs_nothing(self):
        self.assertIsNone(limit_switch.ownership_keys(CONTINUED_SCREEN))

    def test_chooses_copy_and_continue(self):
        self.assertEqual(limit_switch.ownership_keys(OWNERSHIP_SCREEN), ["Down", "Down", "Enter"])

    def test_follows_the_current_selection(self):
        moved = OWNERSHIP_SCREEN.replace("❯ Exit Claude Code", "  Exit Claude Code").replace(
            "    Change login", "  ❯ Change login")
        self.assertEqual(limit_switch.ownership_keys(moved), ["Down", "Enter"])
        on_it = OWNERSHIP_SCREEN.replace("❯ Exit Claude Code", "  Exit Claude Code").replace(
            "    Copy to", "  ❯ Copy to")
        self.assertEqual(limit_switch.ownership_keys(on_it), ["Enter"])

    def test_ignores_other_screens(self):
        self.assertIsNone(limit_switch.ownership_keys("❯ 1. Yes\n  2. No\n"))
        self.assertIsNone(limit_switch.ownership_keys(OWNERSHIP_SCREEN.replace("Copy to person@example.org and continue", "")))
        self.assertIsNone(limit_switch.ownership_keys(""))


class OwnershipWatchTests(unittest.IsolatedAsyncioTestCase):
    def switcher(self):
        switcher = limit_switch_host.LimitSwitching.__new__(limit_switch_host.LimitSwitching)
        switcher.host = type("FakeHost", (), {"tmux": None})()
        return switcher

    def setUp(self):
        gap = patch.object(limit_switch_host, "KEY_GAP", 0)
        gap.start()
        self.addCleanup(gap.stop)

    async def test_answers_the_question_and_its_confirmation(self):
        screens = iter(["  Resuming…\n", OWNERSHIP_SCREEN, CONFIRM_SCREEN, CONTINUED_SCREEN])
        sent = []

        class Pane:
            def __init__(self, *_):
                pass

            async def screen(self):
                return next(screens)

            async def keys(self, *names):
                sent.append(names)

        with patch.object(limit_switch_host.agent_mode, "TmuxPane", Pane):
            answered = await self.switcher().accept_ownership("socket", "$1", timeout=5, interval=0.01)
        self.assertTrue(answered)
        self.assertEqual(sent, [("Down",), ("Down",), ("Enter",), ("Up",), ("Enter",)])

    async def test_gives_up_without_typing(self):
        sent = []

        class Pane:
            def __init__(self, *_):
                pass

            async def screen(self):
                return "  ❯ \n"

            async def keys(self, *names):
                sent.append(names)

        with patch.object(limit_switch_host.agent_mode, "TmuxPane", Pane):
            answered = await self.switcher().accept_ownership("socket", "$1", timeout=0.1, interval=0.01)
        self.assertFalse(answered)
        self.assertEqual(sent, [])
