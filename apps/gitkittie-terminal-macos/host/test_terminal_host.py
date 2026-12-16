import asyncio
import base64
import hashlib
import json
import os
import pty
import shlex
import shutil
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from threading import Event
from unittest.mock import patch
from uuid import uuid4

from aiohttp import ClientSession, WSMsgType, web
from aiohttp.test_utils import TestClient, TestServer

import agent_launch
import agent_mode
import job_sandbox
from codex_runtime_activity import CodexLifecycle, reader_for
import agent_setup
import claude_usage
import host_version
import report_codex_activity
from new_sessions import Project
from report_codex_activity import update
from project_jobs import JobProfile, load_job_profiles
from terminal_discovery import TerminalAdvertisement
from terminal_host import Device, Host, Tmux, claude_screen_state, codex_screen_state, create_app, reconcile_codex_activity, set_size
from terminal_jobs import write_receipt
from terminal_host import agent_roster
from terminal_pairing import PairingStore, SessionAccess, certificate_pin, digest


class DiscoveryTests(unittest.TestCase):
    def test_bonjour_txt_advertises_approval_only_with_a_pin(self):
        pin = "a" * 64
        direct = TerminalAdvertisement("Direct", "https://192.0.2.1:47843", "192.0.2.1", pairing_fingerprint=pin)
        relay = TerminalAdvertisement("Proxy", "https://terminal.example.test", "192.0.2.1")
        self.assertEqual(direct.service.properties[b"pairing"], pin.encode())
        self.assertNotIn(b"pairing", relay.service.properties)


class CodexScreenStateTests(unittest.TestCase):
    def test_recognizes_current_prompt_and_working_indicator(self):
        idle = "  › Ask Codex to do anything\n"
        working = "  • Working (4m 05s • esc to interrupt)\n"
        self.assertEqual(codex_screen_state(idle.encode()), "idle")
        self.assertEqual(codex_screen_state((working + idle).encode()), "running")
        reconnecting = "  ◦ Reconnecting... waiting for network (16s • esc to interrupt)\n"
        self.assertEqual(codex_screen_state((reconnecting + idle).encode()), "running")
        self.assertIsNone(codex_screen_state("Command output: Working (esc to interrupt)".encode()))
        self.assertIsNone(codex_screen_state((working + "later output\n" * 10).encode()))


class ClaudeScreenStateTests(unittest.TestCase):
    def test_reads_claude_prompt_footer(self):
        prompt = "────────────────\n❯\n────────────────\n"
        working = "⏵⏵ bypass permissions on (shift+tab to cycle) · esc to interrupt"
        self.assertEqual(claude_screen_state((prompt + working).encode()), "running")
        self.assertEqual(claude_screen_state((prompt + "? for shortcuts").encode()), "idle")
        self.assertIsNone(claude_screen_state((working + "\n" + prompt).encode()))
        self.assertIsNone(claude_screen_state((prompt + "Choose an option").encode()))


class CodexRuntimeActivityTests(unittest.TestCase):
    def test_recent_hook_cannot_be_overwritten_by_the_previous_turn(self):
        activity = {"agent_state": "running"}
        report = '{"timestamp": 100}'
        reconcile_codex_activity(activity, CodexLifecycle("done", 99), report)
        reconcile_codex_activity(activity, CodexLifecycle("done", 100.5), report)
        self.assertEqual(activity["agent_state"], "running")
        reconcile_codex_activity(activity, CodexLifecycle("done", 101.1), report)
        self.assertEqual(activity["agent_state"], "done")
        activity["agent_state"] = "waiting-for-input"
        reconcile_codex_activity(activity, CodexLifecycle("running", 102), report)
        self.assertEqual(activity["agent_state"], "waiting-for-input")

    def test_latest_root_turn_overrides_idle_prompt_without_treating_subagents_as_root(self):
        with tempfile.TemporaryDirectory() as directory:
            journal = Path(directory) / "rollout.jsonl"

            def add(kind, turn, root, record="event_msg"):
                payload = {"type": kind, "turn_id": turn, "root_turn_id": root}
                with journal.open("a") as events:
                    events.write(json.dumps({"type": record, "payload": payload}) + "\n")

            def activity():
                return reader_for(journal).read(journal).state

            add("task_started", "root", "root")
            add("task_complete", "child", "root")
            add("task_complete", "root", "root", record="response_item")
            self.assertEqual(activity(), "running")
            add("task_complete", "root", "root")
            self.assertEqual(activity(), "done")
            add("task_started", "next", "next")
            add("turn_aborted", "next", "next")
            self.assertEqual(activity(), "idle")


    def test_working_survives_large_output_and_partial_completion(self):
        with tempfile.TemporaryDirectory() as directory:
            journal = Path(directory) / "rollout.jsonl"
            journal.write_bytes(b'{"type":"event_msg","payload":{"type":"task_started"}}\n'
                                + b'{"type":"response_item","payload":"' + b'x' * (9 * 1024 * 1024) + b'"}\n')
            reader = reader_for(journal)
            self.assertEqual(reader.read(journal).state, "running")
            with journal.open("ab") as events:
                events.write(b'{"type":"event_msg","payload":{"type":"task_complete"}}')
            self.assertEqual(reader.read(journal).state, "running")
            with journal.open("ab") as events:
                events.write(b'\n')
            self.assertEqual(reader.read(journal).state, "done")


class JobReceiptTests(unittest.TestCase):
    def test_reader_sees_only_complete_receipts_and_retry_does_not_overwrite(self):
        writing = Event()
        resume = Event()

        class DelayedReceipt(dict):
            def items(self):
                writing.set()
                if not resume.wait(5):
                    raise TimeoutError("Receipt test did not release the writer")
                return super().items()

        with tempfile.TemporaryDirectory() as directory, ThreadPoolExecutor() as workers:
            path = Path(directory) / "receipt.json"
            receipt = {"job": "existing job", "parent": "existing parent"}
            pending = workers.submit(write_receipt, path, DelayedReceipt(receipt))
            try:
                self.assertTrue(writing.wait(5))
                self.assertFalse(path.exists())
            finally:
                resume.set()
            pending.result(timeout=5)

            write_receipt(path, receipt)
            with self.assertRaisesRegex(ValueError, "different job"):
                write_receipt(path, {"job": "other job"})
            self.assertEqual(json.loads(path.read_text()), receipt)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(list(path.parent.iterdir()), [path])


@unittest.skipUnless(shutil.which("tmux"), "tmux is required")
class AgentLaunchTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-agents-")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.tools = self.home / "bin"
        self.tools.mkdir()
        (self.tools / "claude").write_text("#!/bin/sh\n")
        (self.tools / "claude").chmod(0o755)
        shell = patch.object(agent_launch, "login_shell", return_value="/bin/zsh")
        shell.start()
        self.addCleanup(shell.stop)

    def account(self, folder, settings, beside=False):
        (self.home / folder).mkdir()
        (self.home / (".claude.json" if beside else f"{folder}/.claude.json")).write_text(json.dumps(settings))

    def command(self, **choice):
        return agent_launch.launch_command({"tool": "claude", **choice}, str(self.tools), self.home)[1]

    def test_claude_accounts_are_signed_in_configuration_folders(self):
        self.account(".claude", {"oauthAccount": {}}, beside=True)
        self.account(".claude-work", {"oauthAccount": {"organizationName": "Arritech", "emailAddress": "a@example.com"}})
        self.account(".claude-personal", {"oauthAccount": {"organizationName": "a@example.com's Organization"}})
        self.account(".claude-signed-out", {})
        (self.home / ".claudette").mkdir()
        self.assertEqual(agent_launch.accounts("claude", self.home),
                         [{"id": ".claude-personal", "name": "Personal"}, {"id": ".claude-work", "name": "Work (Arritech)"}])
        self.assertEqual(agent_launch.options(str(self.tools), self.home), [{
            "id": "claude", "models": ["fable", "opus", "sonnet", "haiku"],
            "permissions": ["plan", "manual", "accept-edits", "auto", "bypass"],
            "accounts": agent_launch.accounts("claude", self.home)}])

    def test_command_is_built_from_the_validated_choice(self):
        self.account(".claude", {"oauthAccount": {"organizationName": "Home"}}, beside=True)
        self.account(".claude-work", {"oauthAccount": {"organizationName": "Arritech"}})
        self.assertEqual(self.command(), ["/bin/zsh", "-l", "-i", "-c", "claude; exec /bin/zsh -l"])
        self.assertEqual(self.command(permissions="bypass")[4],
                         "claude --dangerously-skip-permissions; exec /bin/zsh -l")
        work = shlex.quote(f"CLAUDE_CONFIG_DIR={self.home / '.claude-work'}")
        self.assertEqual(self.command(model="opus[1m]", permissions="accept-edits", account=".claude-work")[4],
                         f"env {work} claude --model 'opus[1m]' --permission-mode acceptEdits; exec /bin/zsh -l")
        self.assertEqual(self.command(account=".claude")[4], "env -u CLAUDE_CONFIG_DIR claude; exec /bin/zsh -l")
        for choice in ({"model": "opus; rm -rf ~"}, {"model": ""}, {"model": "-x"}, {"permissions": "ask"},
                       {"account": ".claude-other"}, {"account": "../.claude-work"}, {"command": "sh"}, {"tool": "sh"}):
            with self.subTest(choice), self.assertRaises(web.HTTPBadRequest):
                self.command(**choice)
        with self.assertRaises(web.HTTPConflict):
            agent_launch.launch_command({"tool": "codex"}, str(self.tools), self.home)


    def test_a_crew_member_starts_and_resumes_on_duty(self):
        (self.home / ".config" / "gitkittie").mkdir(parents=True, exist_ok=True)
        (self.home / ".config" / "gitkittie" / "device").write_text("pro\n")
        record, command = agent_launch.launch_command(
            {"tool": "claude", "crew": {"role": "slave", "board": " Bronto Bay "}}, str(self.tools), self.home)
        self.assertEqual(json.loads(record)["crew"], {"role": "slave", "board": "Bronto Bay", "handle": "claude-pro"})
        self.assertEqual(command[4], "claude '/crew slave Bronto Bay as claude-pro'; exec /bin/zsh -l")
        # A second Claude Code on this Mac in the same crew is claude-pro-2, the next claude-pro-3.
        record, command = agent_launch.launch_command(
            {"tool": "claude", "crew": {"role": "slave", "board": "Bronto Bay"}}, str(self.tools), self.home,
            lambda board: {"claude-pro", "claude-pro-2"} if board == "Bronto Bay" else set())
        self.assertEqual(json.loads(record)["crew"]["handle"], "claude-pro-3")
        self.assertEqual(command[4], "claude '/crew slave Bronto Bay as claude-pro-3'; exec /bin/zsh -l")
        # An ordinary agent's record keeps its old shape.
        self.assertNotIn("crew", json.loads(agent_launch.launch_command({"tool": "claude"}, str(self.tools), self.home)[0]))
        self.account(".claude", {"oauthAccount": {}}, beside=True)
        resumed = agent_launch.claude_resume_command("0123abcd-0123-4567-89ab-0123456789ab", ".claude", None, "auto",
                                                     self.home, {"role": "master", "board": "Bronto Bay"})
        self.assertTrue(resumed[4].startswith("env -u CLAUDE_CONFIG_DIR claude --resume 0123abcd-0123-4567-89ab-0123456789ab "
                                              "--permission-mode auto '/crew master Bronto Bay as claude-pro';"), resumed[4])
        self.assertEqual(agent_launch.crew_prompt("codex", {"role": "slave", "board": "Arvik"}, self.home),
                         "Use the crew skill: you are the crew slave on the Arvik board, as codex-pro. Catch up, then listen.")
        for crew in ({"role": "boss", "board": "X"}, {"role": "slave"}, {"role": "slave", "board": ""},
                     {"role": "slave", "board": "-x"}, {"role": "slave", "board": "a\nb"},
                     {"role": "slave", "board": "B", "extra": 1}, "slave",
                     {"role": "slave", "board": "B", "members": [{"handle": "sh -c x", "role": "slave"}]},
                     {"role": "slave", "board": "B", "members": [{"handle": "codex-vps", "role": "boss"}]},
                     {"role": "master", "board": "B", "members": [{"handle": "codex-vps", "role": "master"}]},
                     {"role": "slave", "board": "B", "members": "codex-vps"}):
            with self.subTest(crew), self.assertRaises(web.HTTPBadRequest):
                self.command(crew=crew)

    def test_a_crew_member_is_told_who_else_is_in_the_crew(self):
        (self.home / ".config" / "gitkittie").mkdir(parents=True, exist_ok=True)
        (self.home / ".config" / "gitkittie" / "device").write_text("pro")
        crew = agent_launch.crew_choice("claude", {"role": "master", "board": "Bronto", "members": [
            {"handle": "codex-vps", "role": "slave"}, {"handle": "claude-air", "role": "slave"},
            {"handle": "claude-pro", "role": "slave"}]})
        self.assertEqual(crew["members"][0], {"handle": "claude-air", "role": "slave"})
        # Its own handle is left out of "with".
        self.assertEqual(agent_launch.crew_prompt("claude", crew, self.home),
                         "/crew master Bronto as claude-pro with claude-air slave, codex-vps slave")
        self.assertIn("The other members: claude-air slave, claude-pro slave, codex-vps slave.",
                      agent_launch.crew_prompt("codex", crew, self.home))

    def test_the_device_name_comes_from_its_file_or_the_host_name(self):
        self.assertTrue(agent_launch.DEVICE.fullmatch(agent_launch.device_name(self.home)))
        (self.home / ".config" / "gitkittie").mkdir(parents=True, exist_ok=True)
        (self.home / ".config" / "gitkittie" / "device").write_text("VPS\n")
        self.assertEqual(agent_launch.device_name(self.home), "vps")
        self.assertEqual(agent_launch.agent_handle("codex", self.home), "codex-vps")
        self.assertIsNone(agent_launch.agent_handle("aider", self.home))
        (self.home / ".config" / "gitkittie" / "device").write_text("../etc")
        self.assertNotEqual(agent_launch.device_name(self.home), "../etc")


class ClaudeSubagentReportTests(unittest.TestCase):
    def play(self, events, current=None):
        for name, fields in events:
            current = update(current, {"session_id": "s", "hook_event_name": name, "cwd": "/x", **fields}, agent="claude")
        return current

    @staticmethod
    def pre(call, kind="Explore", task="Look around", model=None, parent=None, prompt="private prompt"):
        fields = {"tool_name": "Agent", "tool_use_id": call,
                  "tool_input": {"description": task, "subagent_type": kind, "prompt": prompt,
                                 **({"model": model} if model else {})}}
        return ("PreToolUse", {**fields, **({"agent_id": parent} if parent else {})})

    @staticmethod
    def start(identity, kind="Explore"):
        return ("SubagentStart", {"agent_id": identity, "agent_type": kind})

    @staticmethod
    def post(call, identity, status="completed", model="claude-opus-4-5"):
        return ("PostToolUse", {"tool_name": "Agent", "tool_use_id": call,
                                "tool_response": {"agentId": identity, "status": status, "resolvedModel": model}})

    def rows(self, state):
        return {row["id"]: row for row in state["subagents"]}

    def test_pre_start_post_attach_task_model_and_parent(self):
        state = self.play([("UserPromptSubmit", {}), self.pre("toolu_1", task="Map the  repo\nquickly", model="opus", parent="outer"),
                           self.start("a1"), self.post("toolu_1", "a1", status="async_launched")])
        row = self.rows(state)["a1"]
        self.assertEqual({key: row[key] for key in ("name", "state", "task", "model", "parent", "call")},
                         {"name": "Explore", "state": "running", "task": "Map the repo quickly",
                          "model": "claude-opus-4-5", "parent": "outer", "call": "toolu_1"})
        self.assertIsInstance(row["started"], int)
        self.assertEqual(state["pending"], [])
        done = self.play([self.post("toolu_1", "a1")], state)
        self.assertEqual(self.rows(done)["a1"]["state"], "done")

    def test_post_resolves_parallel_calls_when_arrival_order_guessed_wrong(self):
        state = self.play([self.pre("c1", task="first"), self.pre("c2", task="second"),
                           self.start("b2"), self.start("b1")])
        self.assertEqual(self.rows(state)["b2"]["task"], "first")
        state = self.play([self.post("c2", "b2", "async_launched"), self.post("c1", "b1", "async_launched")], state)
        self.assertEqual((self.rows(state)["b2"]["task"], self.rows(state)["b1"]["task"]), ("second", "first"))
        self.assertEqual(state["pending"], [])
        # A result that arrives before the start of the other row still gets its own data.
        state = self.play([self.pre("c3", task="third"), self.pre("c4", task="fourth"), self.start("b3"), self.start("b4"),
                           self.post("c4", "b3", "async_launched")], state)
        self.assertEqual((self.rows(state)["b3"]["task"], self.rows(state)["b4"]["task"]), ("fourth", "third"))
        # A result for a call whose row has not started yet gives the wrongly taken data back.
        state = self.play([self.pre("c5", task="fifth"), self.pre("c6", task="sixth"), self.start("b5"),
                           self.post("c6", "b5", "async_launched")], state)
        self.assertEqual((self.rows(state)["b5"]["task"], [item["call"] for item in state["pending"]]), ("sixth", ["c5"]))
        state = self.play([self.start("b6")], state)
        self.assertEqual(self.rows(state)["b6"]["task"], "fifth")

    def test_nested_call_records_its_parent_and_bad_values_are_left_out(self):
        state = self.play([self.pre("n1", parent="outer", task="x" * 200, model="bad model!"), self.start("inner")])
        row = self.rows(state)["inner"]
        self.assertEqual((row["parent"], len(row["task"])), ("outer", 80))
        self.assertNotIn("model", row)
        self.play([self.post("n1", "unknown id!", "completed"), self.post("n1", "ghost")], state)
        self.assertEqual(list(self.rows(state)), ["inner"])

    def test_prompt_and_transcripts_are_never_stored(self):
        state = self.play([self.pre("p1", prompt="SECRET PROMPT"), self.start("p"), self.post("p1", "p"),
                           ("SubagentStop", {"agent_id": "p", "agent_type": "Explore",
                                             "agent_transcript_path": "/secret", "last_assistant_message": "SECRET REPLY"})])
        self.assertNotIn("SECRET", json.dumps(state))
        self.assertNotIn("/secret", json.dumps(state))

    def test_done_rows_are_dropped_when_the_next_turn_starts(self):
        state = self.play([self.pre("d1"), self.start("d"), self.post("d1", "d"), self.pre("stale", kind="Other")])
        self.assertEqual(self.rows(state)["d"]["state"], "done")
        state = self.play([self.start("keep", "Plan"), ("UserPromptSubmit", {})], state)
        self.assertEqual(list(self.rows(state)), ["keep"])
        self.assertEqual(state["pending"], [])

    def test_stored_state_stays_under_the_size_cap(self):
        events = [("UserPromptSubmit", {})]
        for index in range(32):
            events += [self.pre(f"call{index}", kind="K" * 80, task="t" * 80, model="m" * 64, parent="p" * 80),
                       self.start(f"{index:02d}" + "i" * 78, "K" * 80)]
        state = None
        for event in events:
            state = self.play([event], state)
            self.assertLessEqual(len(json.dumps(state, ensure_ascii=False, separators=(",", ":")).encode()), 8000)
        self.assertTrue(0 < len(state["subagents"]) < 32)
        self.assertTrue(state["subagents"][-1]["id"].startswith("31"))

    def test_pending_calls_are_limited(self):
        state = self.play([self.pre(f"q{index}") for index in range(20)])
        self.assertEqual([item["call"] for item in state["pending"]], [f"q{index}" for index in range(4, 20)])

    def test_hook_settings_match_only_agent_tool_calls(self):
        claude = report_codex_activity.hook_settings("claude", ["/py", "/hook.py"], "/bin/tmux")["hooks"]
        self.assertEqual({event: group[0].get("matcher") for event, group in claude.items()
                          if "matcher" in group[0]}, {"PreToolUse": "Agent", "PostToolUse": "Agent"})
        self.assertEqual(shlex.split(claude["Stop"][0]["hooks"][0]["command"]),
                         ["/py", "/hook.py", "--tmux", "/bin/tmux", "--agent", "claude"])
        codex = report_codex_activity.hook_settings("codex", ["/py"], "tmux")["hooks"]
        self.assertNotIn("PreToolUse", codex)
        self.assertEqual(report_codex_activity.MODEL_NAME.pattern, agent_launch.MODEL.pattern)

    def test_roster_passes_valid_optional_fields_and_drops_invalid_ones(self):
        def roster(**row):
            report = {"session": "s", "agent": "claude", "state": "running", "timestamp": int(time.time()),
                      "subagents": [{"id": "a", "name": "Explore", "state": "running", **row}], "pending": [{"name": "x"}]}
            return agent_roster(json.dumps(report), "claude")

        good = {"task": "Map it", "model": "opus", "started": 1_700_000_000, "parent": "outer", "call": "toolu_1"}
        self.assertEqual(roster(**good)["subagent_roster"],
                         [{"id": "a", "name": "Explore", "state": "running", **{k: v for k, v in good.items() if k != "call"}}])
        bad = roster(task="x" * 81, model="no way", started=True, parent="a b")["subagent_roster"]
        self.assertEqual(bad, [{"id": "a", "name": "Explore", "state": "running"}])
        self.assertEqual(roster(started=10 ** 12)["subagent_roster"][0].get("started"), None)
        self.assertEqual(roster(task="line\nbreak")["subagent_roster"][0].get("task"), None)
        self.assertNotIn("pending", roster(**good))


class AgentSetupTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-setup-")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.folder = self.home / ".claude-work"
        self.folder.mkdir()
        self.instructions = self.home / "Projects" / "Agents"

    def entry_file(self):
        self.instructions.mkdir(parents=True)
        (self.instructions / "AGENTS.md").write_text("# Agents\n")

    def install(self, **arguments):
        agent_setup.install_hooks(self.folder, "/bin/tmux", ["/py", "/hook/report_codex_activity.py"], **arguments)
        return json.loads((self.folder / "settings.json").read_text())

    def test_hooks_are_reported_missing_partial_and_installed(self):
        self.assertFalse(agent_setup.hooks_installed("claude", self.folder, self.home))
        self.assertIsNone(agent_setup.hooks_installed("codex", self.folder, self.home))
        events = report_codex_activity.AGENT_EVENTS["claude"]
        command = {"hooks": [{"type": "command", "command": "/x/terminal-host agent-activity --agent claude"}]}
        (self.folder / "settings.json").write_text(json.dumps({"hooks": {event: [command] for event in events[1:]}}))
        self.assertFalse(agent_setup.hooks_installed("claude", self.folder, self.home))
        (self.folder / "settings.json").write_text(json.dumps({"hooks": {event: [command] for event in events}}))
        self.assertTrue(agent_setup.hooks_installed("claude", self.folder, self.home))
        (self.folder / "settings.json").write_text("{not json")
        self.assertFalse(agent_setup.hooks_installed("claude", self.folder, self.home))
        default = self.home / ".claude"
        default.mkdir()
        (default / "settings.json").write_text(json.dumps({"hooks": {event: [command] for event in events}}))
        self.assertTrue(agent_setup.hooks_installed("claude", default, self.home))

    def test_install_merges_with_other_hooks_and_settings_and_is_idempotent(self):
        existing = {"model": "opus", "permissions": {"allow": ["Bash(ls)"]},
                    "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}],
                              "Notification": [{"hooks": [{"type": "command", "command": "ping"}]}]}}
        path = self.folder / "settings.json"
        path.write_text(json.dumps(existing))
        path.chmod(0o640)
        settings = self.install()
        self.assertEqual(settings["model"], "opus")
        self.assertEqual(settings["permissions"], existing["permissions"])
        self.assertEqual(settings["hooks"]["Notification"], existing["hooks"]["Notification"])
        self.assertEqual(settings["hooks"]["Stop"][0], existing["hooks"]["Stop"][0])
        self.assertEqual(len(settings["hooks"]["Stop"]), 2)
        self.assertEqual(settings["hooks"]["PreToolUse"][0]["matcher"], "Agent")
        self.assertTrue(agent_setup.hooks_installed("claude", self.folder, self.home))
        self.assertEqual(path.stat().st_mode & 0o7777, 0o640)
        written = path.read_text()
        self.install()
        self.assertEqual(path.read_text(), written)
        self.assertEqual([item.name for item in self.folder.iterdir()], ["settings.json"])

    def test_install_creates_missing_settings_and_refuses_files_it_cannot_merge(self):
        self.assertTrue(self.install()["hooks"])
        for text in ("{broken", "[]", '{"hooks": []}', '{"hooks": {"Stop": {}}}'):
            (self.folder / "settings.json").write_text(text)
            with self.subTest(text), self.assertRaises(web.HTTPConflict):
                agent_setup.install_hooks(self.folder, "/bin/tmux", ["/py"])
            self.assertEqual((self.folder / "settings.json").read_text(), text)
        (self.folder / "settings.json").unlink()
        (self.folder / "settings.json").symlink_to(self.home / "elsewhere.json")
        with self.assertRaises(web.HTTPConflict):
            agent_setup.install_hooks(self.folder, "/bin/tmux", ["/py"])
        self.assertFalse((self.home / "elsewhere.json").exists())

    def test_host_entry_point_is_the_running_hook_program(self):
        entry = agent_setup.host_entry_point()
        self.assertEqual(entry[0], sys.executable)
        self.assertTrue(entry[1].endswith("report_codex_activity.py"))
        with patch.object(sys, "_MEIPASS", "/bundle", create=True):
            self.assertEqual(agent_setup.host_entry_point(), [sys.executable, "agent-activity"])

    def test_instructions_link_is_read_from_the_account_or_default_file(self):
        link = lambda: agent_setup.instructions_linked("claude", self.folder, self.home, self.instructions)
        self.assertIsNone(link())
        self.entry_file()
        self.assertFalse(link())
        (self.folder / "CLAUDE.md").write_text("Read ~/Projects/Agents/AGENTS.md\n")
        self.assertTrue(link())
        (self.folder / "CLAUDE.md").write_text(f"Read {self.instructions}\n")
        self.assertTrue(link())
        (self.folder / "CLAUDE.md").unlink()
        (self.home / ".claude").mkdir()
        (self.home / ".claude" / "CLAUDE.md").write_text("See ~/Projects/Agents\n")
        self.assertTrue(link())
        codex = self.home / ".codex"
        codex.mkdir()
        self.assertFalse(agent_setup.instructions_linked("codex", codex, self.home, self.instructions))
        (codex / "AGENTS.md").write_text("~/Projects/Agents")
        self.assertTrue(agent_setup.instructions_linked("codex", codex, self.home, self.instructions))

    def test_instructions_block_is_appended_once_and_existing_text_is_kept(self):
        self.entry_file()
        target = self.folder / "CLAUDE.md"
        original = "# Mine\r\nkeep   this\n\né no trailing newline".encode()
        target.write_bytes(original)
        agent_setup.install_instructions("claude", self.folder, self.home, self.instructions)
        written = target.read_bytes()
        self.assertTrue(written.startswith(original))
        block = written[len(original):].decode()
        self.assertEqual(block.count(agent_setup.BLOCK_START), 1)
        self.assertIn("Read `~/Projects/Agents/AGENTS.md` first and follow it;", block)
        self.assertTrue(block.rstrip().endswith(agent_setup.BLOCK_END))
        agent_setup.install_instructions("claude", self.folder, self.home, self.instructions)
        self.assertEqual(target.read_bytes(), written)
        self.assertTrue(agent_setup.instructions_linked("claude", self.folder, self.home, self.instructions))
        fresh = self.home / ".claude-new"
        fresh.mkdir()
        agent_setup.install_instructions("claude", fresh, self.home, self.instructions)
        self.assertTrue((fresh / "CLAUDE.md").read_text().startswith(agent_setup.BLOCK_START))

    def test_instructions_refuse_a_missing_entry_file_or_a_linked_target(self):
        with self.assertRaises(web.HTTPConflict):
            agent_setup.install_instructions("claude", self.folder, self.home, self.instructions)
        self.entry_file()
        (self.folder / "CLAUDE.md").symlink_to(self.home / "shared.md")
        with self.assertRaises(web.HTTPConflict):
            agent_setup.install_instructions("claude", self.folder, self.home, self.instructions)
        self.assertFalse((self.home / "shared.md").exists())

    def test_instructions_info_reads_the_revision_without_changing_the_folder(self):
        self.assertIsNone(agent_setup.instructions_info(self.instructions, self.home))
        self.entry_file()
        self.assertEqual(agent_setup.instructions_info(self.instructions, self.home),
                         {"path": "~/Projects/Agents", "revision": None, "committed_at": None})
        git = ["git", "-C", str(self.instructions), "-c", "user.name=t", "-c", "user.email=t@example.com"]
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-q", "-m", "x"], check=True)
        expected = subprocess.check_output([*git, "rev-parse", "--short", "HEAD"], text=True).strip()
        before = subprocess.check_output([*git, "status", "--porcelain"], text=True)
        info = agent_setup.instructions_info(self.instructions, self.home)
        self.assertEqual((info["revision"], type(info["committed_at"])), (expected, int))
        self.assertEqual(subprocess.check_output([*git, "status", "--porcelain"], text=True), before)

    def test_snapshot_is_cached_until_an_action_succeeds(self):
        tools = self.home / "bin"
        tools.mkdir()
        (tools / "claude").write_text("#!/bin/sh\n")
        (tools / "claude").chmod(0o755)
        (self.folder / ".claude.json").write_text(json.dumps({"oauthAccount": {"organizationName": "Work"}}))
        self.entry_file()
        setup = agent_setup.AgentSetup()
        agents, info = setup.snapshot(str(tools), self.home)
        self.assertEqual(agents[0]["accounts"], [{"id": ".claude-work", "name": "Work (Work)",
                                                  "hooks": False, "instructions": False, "usage": False}])
        (self.folder / "CLAUDE.md").write_text("~/Projects/Agents")
        self.assertIs(setup.snapshot(str(tools), self.home)[0], agents)
        refreshed, _ = setup.apply("claude", ".claude-work", "hooks", str(tools), self.home, "/bin/tmux")
        self.assertEqual(refreshed[0]["accounts"][0]["hooks"], True)
        self.assertEqual(refreshed[0]["accounts"][0]["instructions"], True)
        for arguments in (("sh", ".claude-work", "hooks"), ("claude", ".nope", "hooks"), ("claude", "../x", "hooks"),
                          ("claude", ".claude-work", "other")):
            with self.subTest(arguments), self.assertRaises(web.HTTPBadRequest):
                setup.apply(*arguments, str(tools), self.home, "/bin/tmux")
        self.assertEqual(sorted(path.name for path in self.home.iterdir()), [".claude-work", "Projects", "bin"])


class HostTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="gkt-")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.socket = self.root / "t"
        self.project_dir = self.root / "literal-#{session_name};"
        self.project_dir.mkdir()
        self.project_socket = self.root / "project-t"
        prompt = "gitkittie-ready$"
        self.tmux("new-session", "-d", "-e", f"PS1={prompt}", "-s", "before pairing", "/bin/sh", "-i")
        self.addCleanup(self.tmux, "kill-server")
        # Tests that start a session through the host leave a server on the project socket.
        self.addCleanup(subprocess.run, ["tmux", "-S", str(self.project_socket), "kill-server"], capture_output=True)
        for _ in range(100):
            if self.tmux("capture-pane", "-p", "-t", "before pairing").rstrip().endswith(prompt):
                break
            await asyncio.sleep(0.05)
        else:
            self.fail("scratch shell did not display its prompt")
        ready = self.root / "shell-ready"
        self.tmux("send-keys", "-t", "before pairing", f"touch {shlex.quote(str(ready))}", "Enter")
        await self.wait_for(ready)
        await self.start_host()

    async def start_host(self, profiles=None, *, relative_jobs=False, home_shell=False, pairing=None, port=None, boot_id=None):
        credentials = {
            "a" * 32: Device("Mac", True, restart=True, projects=frozenset({"website"}),
                             jobs=frozenset({"website/check", "website/hold", "website/offline-check"}), shell=home_shell),
            "b" * 32: Device("iPhone", True),
            "c" * 32: Device("Viewer", False),
            "d" * 32: Device("Other administrator", True, restart=True, manage_host=True, jobs=frozenset({"website/check"})),
            "e" * 32: Device("Job observer", False, observe_jobs=frozenset({"website/hold"})),
        }
        sockets = {"test": str(self.socket), "project": str(self.project_socket)}
        job_root = self.root / "jobs"
        if relative_jobs:
            job_root = Path(os.path.relpath(job_root))
        host = Host(Tmux("tmux", sockets, share_seconds=0), credentials, restart_db=self.root / "restarts.sqlite3",
                    projects={} if home_shell else {"website": Project("Website", self.project_dir.resolve(), "project")},
                    job_profiles=profiles, job_root=job_root, pairing=pairing, boot_id=boot_id)
        self.host = host
        self.client = TestClient(TestServer(create_app(host), port=port))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    def tmux(self, *args):
        return subprocess.check_output(["tmux", "-S", str(self.socket), "-f", "/dev/null", *args], text=True).strip()

    def headers(self, token, **other):
        return {"Authorization": f"Bearer {token * 32}", **other}

    async def context(self):
        response = await self.client.get("/v1/sessions", headers=self.headers("a"))
        self.assertEqual(response.status, 200)
        payload = await response.json()
        self.assertEqual(payload["errors"], {})
        self.assertEqual(len(payload["sessions"]), 1)
        target = payload["sessions"][0]
        self.assertEqual(target["name"], "before pairing")
        return {key: target[key] for key in ("socket", "id", "generation")}

    async def controller(self, peer, expected):
        async with asyncio.timeout(5):
            while True:
                message = await peer.receive()
                if message.type == WSMsgType.TEXT:
                    data = message.json()
                    if data["name"] == expected:
                        return data
                elif message.type != WSMsgType.BINARY:
                    self.fail(f"Unexpected socket message: {message.type}")

    async def wait_for(self, file):
        for _ in range(100):
            if file.exists():
                return
            await asyncio.sleep(.05)
        self.fail(f"did not receive {file.name}")

    async def test_auth_and_stale_generation(self):
        self.assertEqual((await self.client.get("/v1/sessions")).status, 401)
        self.assertEqual((await self.client.get("/v1/sessions", headers=self.headers("a", Origin="https://example.org"))).status, 403)
        target = await self.context()
        target["generation"] = "old"
        response = await self.client.get("/v1/attach", params=target, headers=self.headers("a"))
        self.assertEqual(response.status, 409)

    async def test_inventory_works_with_an_ascii_locale(self):
        expected = await self.context()
        with patch.dict(os.environ, {"LANG": "C", "LC_ALL": "C", "LC_CTYPE": "C"}):
            async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
                self.assertEqual(response.status, 200)
                inventory = await response.json()
        self.assertEqual(inventory["errors"], {})
        self.assertIn(expected["id"], [session["id"] for session in inventory["sessions"]])

    async def test_inventory_only_displays_fresh_agent_reports_from_the_active_pane(self):
        target = await self.context()
        active = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")
        sibling = self.tmux("split-window", "-d", "-P", "-F", "#{pane_id}", "-t", active)
        now = int(time.time())

        async def activity():
            async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
                payload = await response.json()
                self.assertEqual(payload["errors"], {})
                session = payload["sessions"][0]
                return tuple(session[key] for key in ("agent_name", "agent_state", "subagents_working", "subagents_done"))

        self.assertEqual(await activity(), (None, None, None, None))
        self.tmux("set-option", "-p", "-t", sibling, "@gitkittie_agent_state", f"{now}:needs-attention:claude:2:1")
        self.assertEqual(await activity(), (None, None, None, None))
        for value, expected in [(f"{now}:waiting-for-input", (None, "waiting-for-input", None, None)),
                                (f"{now}:running:codex:3:2", ("codex", "running", 3, 2)),
                                (f"{now}:done:codex:0:5", ("codex", "done", 0, 5)),
                                (f"{now-240}:needs-attention:codex:1:0", (None, None, None, None)),
                                (f"{now}:running:codex:-1:0", (None, None, None, None)),
                                (f"{now}:other", (None, None, None, None))]:
            self.tmux("set-option", "-p", "-t", active, "@gitkittie_agent_state", value)
            self.assertEqual(await activity(), expected)
        self.tmux("select-pane", "-t", sibling)
        self.assertEqual(await activity(), ("claude", "needs-attention", 2, 1))

    async def test_subagent_roster_is_validated_in_inventory(self):
        target = await self.context()
        active = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")
        now = int(time.time())
        report = {"timestamp": now, "agent": "codex", "state": "running", "subagents": [
            {"id": "a", "name": "Research", "state": "running", "message": "private agent output"},
            {"id": "b", "name": "Tests", "state": "done"},
            {"id": "c", "name": "Build", "state": "queued"},
        ]}

        async def inventory(value):
            self.tmux("set-option", "-p", "-t", active, "@gitkittie_agent_state", json.dumps(value))
            async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
                payload = await response.json()
                self.assertEqual(payload["errors"], {})
                return payload["sessions"][0]

        entry = await inventory(report)
        self.assertEqual(entry["agent_name"], "codex")
        self.assertEqual(entry["subagents_working"], 1)
        self.assertEqual(entry["subagents_done"], 1)
        self.assertEqual(entry["subagent_roster"][0], {"id": "a", "name": "Research", "state": "running"})
        self.assertEqual((await inventory({**report, "state": "done"}))["agent_state"], "running")
        self.assertEqual((await inventory({**report, "state": "waiting-for-input"}))["agent_state"], "waiting-for-input")
        self.assertIsNone((await inventory({**report, "timestamp": now - 600}))["subagent_roster"])
        self.assertIsNone((await inventory({**report, "timestamp": 10 ** 500}))["subagent_roster"])
        self.assertIsNone((await inventory({**report, "subagents": report["subagents"] * 2}))["subagent_roster"])

    async def test_codex_hook_publishes_subagents_and_drops_transcript_content(self):
        target = await self.context()
        pane = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")
        tmux = self.tmux("display-message", "-p", "-t", pane, "#{socket_path},#{pid},0")
        env = {**os.environ, "TMUX": tmux, "TMUX_PANE": pane}
        script = Path(__file__).with_name("report_codex_activity.py")
        for name in ("UserPromptSubmit", "SubagentStart", "SubagentStop"):
            body = {"session_id": "test-thread", "hook_event_name": name,
                    "agent_id": "research", "agent_type": "Research", "last_assistant_message": "private data"}
            completed = subprocess.run([sys.executable, str(script)], input=json.dumps(body), text=True,
                                       env=env, check=True, capture_output=True)
            self.assertEqual(completed.stdout.strip(), "{}")
        response = await self.client.get("/v1/sessions", headers=self.headers("a"))
        session = (await response.json())["sessions"][0]
        self.assertEqual(session["subagent_roster"], [{"id": "research", "name": "Research", "state": "done"}])
        self.assertNotIn("private data", self.tmux("show-options", "-pqv", "-t", pane, "@gitkittie_agent_state"))

    async def test_session_conversation_endpoint(self):
        target = await self.context()
        home = Path(tempfile.mkdtemp(prefix="gkt-home-", dir=self.root)).resolve()
        transcript = home / ".claude" / "projects" / "-work-app" / "s1.jsonl"
        transcript.parent.mkdir(parents=True)
        lines = [json.dumps({"type": "user" if i % 2 == 0 else "assistant", "uuid": f"u{i}",
                             "message": {"content": [{"type": "text", "text": f"invented line {i}"}]}}) for i in range(5)]
        transcript.write_text("\n".join(lines) + "\n")
        stray = home / "stray.jsonl"
        stray.write_text(lines[0] + "\n")
        active = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")

        def report(path):
            self.tmux("set-option", "-p", "-t", active, "@gitkittie_agent_state", json.dumps({
                "timestamp": int(time.time()), "agent": "claude", "state": "idle", "session": "s1",
                "subagents": [], "transcript": str(path)}))

        async def fetch(token="c", **extra):
            return await self.client.get("/v1/session-conversation", params={**target, **extra},
                                         headers=self.headers(token) if token else {})

        with patch.object(Path, "home", return_value=home):
            report(transcript)
            inventory = await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json()
            self.assertTrue(inventory["sessions"][0]["conversation"])
            self.assertNotIn("transcript", json.dumps(inventory))
            self.assertNotIn(str(home), json.dumps(inventory))
            async with await fetch() as response:  # a viewing device may read
                self.assertEqual(response.status, 200)
                self.assertEqual(response.headers.get("Cache-Control"), "no-store")
                page = await response.json()
            self.assertEqual(page["agent"], "claude")
            self.assertEqual([m["text"] for m in page["messages"]], [f"invented line {i}" for i in range(5)])
            self.assertFalse(page["more"])
            async with await fetch(after=str(page["end"])) as response:
                self.assertEqual((await response.json())["messages"], [])
            async with await fetch(live="1") as response:  # the live state rides along when asked for
                live = (await response.json())["live"]
            self.assertEqual((live["turn_open"], live["calls"]), (True, []))
            async with await fetch() as response:
                self.assertNotIn("live", await response.json())
            started = time.monotonic()
            async with await fetch(after=str(page["end"]), wait="1") as response:  # nothing new: held, then empty
                self.assertEqual((await response.json())["messages"], [])
            self.assertGreaterEqual(time.monotonic() - started, 0.9)

            async def append_soon():
                await asyncio.sleep(0.3)
                with open(transcript, "a") as stream:
                    stream.write(json.dumps({"type": "assistant", "uuid": "late",
                                             "message": {"content": [{"type": "text", "text": "arrived"}]}}) + "\n")
            writer = asyncio.ensure_future(append_soon())
            started = time.monotonic()
            async with await fetch(after=str(page["end"]), wait="20") as response:  # answered as the line lands
                self.assertEqual([m["text"] for m in (await response.json())["messages"]], ["arrived"])
            await writer
            self.assertLess(time.monotonic() - started, 5)
            transcript.write_text("\n".join(lines) + "\n")
            async with await fetch(limit="2") as response:
                small = await response.json()
            self.assertEqual(len(small["messages"]), 2)
            self.assertTrue(small["more"])
            async with await fetch(before=str(small["start"]), limit="2") as response:
                self.assertEqual([m["text"] for m in (await response.json())["messages"]],
                                 ["invented line 1", "invented line 2"])
            for bad in ({"before": "x"}, {"limit": "-1"}, {"before": "1", "after": "1"}, {"before": "3"}):
                async with await fetch(**bad) as response:
                    self.assertEqual(response.status, 400, bad)
            async with await fetch(token=None) as response:
                self.assertEqual(response.status, 401)
            async with await self.client.get("/v1/session-conversation", params={**target, "generation": "stale"},
                                             headers=self.headers("c")) as response:
                self.assertEqual(response.status, 409)
            report(stray)  # outside the account's projects folder
            async with await fetch() as response:
                self.assertEqual(response.status, 404)
                self.assertIn("No conversation found", await response.text())
            report(transcript)
            self.tmux("set-option", "-p", "-t", active, "@gitkittie_agent_state", "")
            async with await fetch() as response:  # no agent detected
                self.assertEqual(response.status, 404)

    async def test_inventory_reports_successful_sources_separately_from_unavailable_ones(self):
        self.project_socket.touch()
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200)
            inventory = await response.json()
        self.assertEqual(inventory["online_sources"], ["test"])
        self.assertIn("project", inventory["errors"])
        self.assertEqual([item["socket"] for item in inventory["sessions"]], ["test"])
        self.project_socket.unlink()
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            inventory = await response.json()
        self.assertEqual(inventory["online_sources"], ["project", "test"])
        self.assertEqual(inventory["errors"], {})

    async def test_viewing_device_can_read_history_for_the_current_session_generation(self):
        target = await self.context()
        marker = self.root / "history-ready"
        self.tmux("send-keys", "-t", target["id"],
                  f"printf 'saved history line\\n'; seq 1 70; touch {marker}", "Enter")
        await self.wait_for(marker)
        async with self.client.get("/v1/history", params=target, headers=self.headers("c")) as response:
            self.assertEqual(response.status, 200)
            self.assertEqual(response.headers.get("Cache-Control"), "no-store")
            self.assertIn("saved history line", (await response.json())["lines"])
        async with self.client.get("/v1/history", params={**target, "generation": "stale"},
                                   headers=self.headers("c")) as response:
            self.assertEqual(response.status, 409)

    async def test_each_attachment_uses_its_own_viewport(self):
        target = await self.context()
        target.update(columns="65", rows="29")
        peer = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("a"))
        try:
            await self.controller(peer, None)
            for _ in range(100):
                size = self.tmux("list-clients", "-F", "#{client_width}x#{client_height}")
                if size == "65x29":
                    break
                await asyncio.sleep(.02)
            self.assertEqual(size, "65x29")

            await peer.send_json({"type": "resize", "columns": 54, "rows": 20})
            for _ in range(100):
                size = self.tmux("list-clients", "-F", "#{client_width}x#{client_height}")
                if size == "54x20":
                    break
                await asyncio.sleep(.02)
            self.assertEqual(size, "54x20")
        finally:
            await peer.close()

    @unittest.skipUnless(shutil.which("vim"), "Vim is required for the full-screen resize check")
    async def test_remote_resize_reaches_the_running_full_screen_program(self):
        target = await self.context()
        self.tmux("set-option", "-t", target["id"], "status", "off")
        initial = self.root / "vim-initial-size"
        edited = self.root / "vim-edited"
        resized = self.root / "vim-new-size"

        def vim_snapshot(path, include_buffer=False):
            quoted = str(path).replace("'", "''")
            values = "join([&columns, &lines], 'x')"
            if include_buffer:
                values += ", getline(1)"
            return (f"call writefile([{values}], '{quoted}.tmp')"
                    f" | call rename('{quoted}.tmp', '{quoted}')")

        params = {**target, "columns": "65", "rows": "29"}
        async with self.client.ws_connect("/v1/attach", params=params, headers=self.headers("a")) as peer:
            await peer.send_json({"type": "take_control"})
            self.assertTrue((await self.controller(peer, "Mac"))["you_control"])
            # tmux can report its own new dimensions before Vim processes SIGWINCH.
            observed_resize = ("autocmd VimResized * if &columns == 100 && &lines == 36 | "
                               f"{vim_snapshot(resized, include_buffer=True)} | endif")
            observed_edit = f"autocmd InsertLeave * {vim_snapshot(edited, include_buffer=True)}"
            command = [shutil.which("vim"), "-u", "NONE", "-i", "NONE", "-n",
                       "-c", observed_resize, "-c", observed_edit, "-c", vim_snapshot(initial)]
            await peer.send_bytes((shlex.join(command) + "\r").encode())
            await self.wait_for(initial)
            self.assertEqual(initial.read_text().strip(), "65x29")
            await peer.send_bytes(b"iunsaved text\x1b")
            await self.wait_for(edited)
            self.assertEqual(edited.read_text().splitlines(), ["65x29", "unsaved text"])
            await peer.send_json({"type": "resize", "columns": 100, "rows": 36})
            await self.wait_for(resized)
            self.assertEqual(resized.read_text().splitlines(), ["100x36", "unsaved text"])
            await peer.send_bytes(b":q!\r")

    async def test_controller_can_select_a_tmux_split_with_mouse_reporting(self):
        target = await self.context()
        self.tmux("set-option", "-t", target["id"], "mouse", "on")
        original = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")
        sibling = self.tmux("split-window", "-h", "-d", "-P", "-F", "#{pane_id}", "-t", original)
        params = {**target, "columns": "90", "rows": "30"}
        async with self.client.ws_connect("/v1/attach", params=params, headers=self.headers("a")) as peer:
            await peer.send_json({"type": "take_control"})
            self.assertTrue((await self.controller(peer, "Mac"))["you_control"])
            for _ in range(100):
                width = self.tmux("display-message", "-p", "-t", target["id"], "#{window_width}")
                if width == "90":
                    break
                await asyncio.sleep(.02)
            self.assertEqual(width, "90")
            offset = self.tmux("display-message", "-p", "-t", sibling, "#{pane_left} #{pane_top}")
            left, top = (int(value) + 2 for value in offset.split())
            await peer.send_bytes(f"\x1b[<0;{left};{top}M\x1b[<0;{left};{top}m".encode())
            for _ in range(100):
                active = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")
                if active == sibling:
                    break
                await asyncio.sleep(.02)
            self.assertEqual(active, sibling)

    async def test_direct_tmux_keyboard_still_works_with_a_remote_controller(self):
        target = await self.context()
        async with self.client.ws_connect("/v1/attach", params=target, headers=self.headers("b")) as phone:
            await phone.send_json({"type": "take_control"})
            self.assertTrue((await self.controller(phone, "iPhone"))["you_control"])

            master, slave = pty.openpty()
            set_size(master, 92, 30)
            process = None
            try:
                tty = os.ttyname(slave)
                env = {key: value for key, value in os.environ.items() if key not in {"TMUX", "TMUX_PANE"}}
                env["TERM"] = "xterm-256color"
                process = subprocess.Popen(
                    ["tmux", "-N", "-S", str(self.socket), "attach-session", "-t", target["id"]],
                    stdin=slave, stdout=slave, stderr=slave, env=env,
                )
                for _ in range(100):
                    if tty in self.tmux("list-clients", "-F", "#{client_tty}").splitlines():
                        break
                    self.assertIsNone(process.poll(), "The independent tmux client exited before attaching")
                    await asyncio.sleep(.02)
                else:
                    self.fail("The independent tmux client did not attach")

                direct = self.root / "direct-input"
                os.write(master, f"touch {shlex.quote(str(direct))}\r".encode())
                await self.wait_for(direct)

                remote = self.root / "remote-input"
                await phone.send_json({"type": "resize", "columns": 45, "rows": 21})
                await phone.send_bytes(f"touch {shlex.quote(str(remote))}\r".encode())
                await self.wait_for(remote)
                width = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_width}")
                self.assertEqual(width, "92")
            finally:
                os.close(master)
                os.close(slave)
                if process is not None:
                    if process.poll() is None:
                        process.terminate()
                    await asyncio.to_thread(process.wait, 5)

    async def test_input_follows_the_controller_and_reconnect_keeps_the_shell(self):
        target = await self.context()
        pid = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_pid}")
        mac = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("a"))
        phone = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("b"))
        view = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("c"))

        await view.send_json({"type": "take_control"})
        await view.send_bytes(f"touch {self.root / 'reader'}\r".encode())
        await mac.send_json({"type": "take_control"})
        self.assertTrue((await self.controller(mac, "Mac"))["you_control"])
        self.assertFalse((await self.controller(phone, "Mac"))["you_control"])
        await mac.send_bytes(f"touch {self.root / 'first'}\r".encode())
        await self.wait_for(self.root / "first")

        await phone.send_json({"type": "take_control"})
        self.assertTrue((await self.controller(phone, "iPhone"))["you_control"])
        self.assertFalse((await self.controller(mac, "iPhone"))["you_control"])
        await mac.send_bytes(f"touch {self.root / 'previous'}\r".encode())
        await phone.send_bytes(f"touch {self.root / 'second'}\r".encode())
        await self.wait_for(self.root / "second")
        self.assertFalse((self.root / "reader").exists())
        self.assertFalse((self.root / "previous").exists())

        for peer in (phone, view, mac):
            await peer.close()
        reconnect = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("b"))
        self.assertFalse((await self.controller(reconnect, None))["you_control"])
        self.assertEqual(self.tmux("display-message", "-p", "-t", target["id"], "#{pane_pid}"), pid)
        await reconnect.close()

    async def test_one_time_pairing_and_live_revocation(self):
        await self.client.close()
        path = self.root / "pairings.sqlite3"
        admin = PairingStore(path)
        self.addCleanup(admin.close)
        await self.start_host(pairing=PairingStore(path))
        invite = admin.invite("https://terminal.example.test", "Test phone", True)
        body = {"secret": invite["secret"]}
        origin = await self.client.post("/v1/pair", json=body, headers={"Origin": "https://other.example.test"})
        self.assertEqual(origin.status, 403)
        replies = await asyncio.gather(*(self.client.post("/v1/pair", json=body) for _ in range(2)))
        self.assertEqual(sorted(reply.status for reply in replies), [200, 401])
        token = (await next(reply for reply in replies if reply.status == 200).json())["token"]
        self.assertNotIn(token.encode(), path.read_bytes())
        auth = {"Authorization": f"Bearer {token}"}
        inventory = await self.client.get("/v1/sessions", headers=auth)
        self.assertEqual(inventory.status, 200)
        self.assertIn("@home", [p["id"] for p in (await inventory.json())["projects"]])
        target = await self.context()
        async with self.client.ws_connect("/v1/attach", params=target, headers=auth) as viewer:
            await viewer.send_json({"type": "take_control"})
            self.assertTrue((await self.controller(viewer, "Test phone"))["you_control"])
            identity, *_ = admin.lookup(token)
            self.assertTrue(admin.revoke(identity))
            response = await self.client.get("/v1/sessions", headers=auth)
            self.assertEqual(response.status, 401)
            async with asyncio.timeout(5):
                while (await viewer.receive()).type not in (WSMsgType.CLOSE, WSMsgType.CLOSED):
                    pass

    @unittest.skipUnless(shutil.which("openssl"), "openssl is required")
    async def test_approval_registers_only_the_confirmed_requester(self):
        certificate = self.root / "test.pem"
        key = self.root / "test-key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-keyout", str(key), "-out", str(certificate)],
                       check=True, capture_output=True)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(certificate, key)
        pin = certificate_pin(certificate)
        store = PairingStore(self.root / "approval.sqlite3")
        host = Host(Tmux("tmux", {"test": str(self.socket)}, share_seconds=0),
                    {"a" * 32: Device("This Mac", True), "b" * 32: Device("Another device", True)},
                    pairing=store)
        runner = web.AppRunner(create_app(host, pairing_requests=True, pairing_pin=pin))
        await runner.setup()
        self.addAsyncCleanup(runner.cleanup)
        remote = web.TCPSite(runner, "127.0.0.1", 0, ssl_context=tls)
        local = web.TCPSite(runner, "127.0.0.1", 0)
        await remote.start()
        await local.start()
        secure_port, local_port = [address[1] for address in runner.addresses]
        base = f"https://127.0.0.1:{secure_port}"
        local_route = f"http://127.0.0.1:{local_port}/v1/pair-approval"
        route = f"{base}/v1/pair-approval"
        token = "T" * 43
        verifier = hashlib.sha256(token.encode()).hexdigest()
        body = {"device": "iPhone", "verifier": verifier}
        client_tls = ssl.create_default_context(cafile=str(certificate))
        client_tls.check_hostname = False

        async with ClientSession() as client:
            async def send(method, url, **kwargs):
                return await client.request(method, url, ssl=client_tls, **kwargs)

            for url, headers in [(local_route, {}), (route, {"Origin": "https://example.test"})]:
                self.assertEqual((await send("POST", url, json=body, headers=headers)).status, 403)
            first = await send("POST", route, json=body)
            self.assertEqual(first.status, 200)
            receipt = (await first.json())["receipt"]
            decision = {"accept": True}
            claim = route + "/" + receipt
            admin = local_route + "/" + receipt
            self.assertEqual((await send("POST", claim, headers=self.headers("a"), json=decision)).status, 403)
            self.assertEqual((await send("POST", admin, headers=self.headers("b"), json=decision)).status, 403)
            self.assertEqual((await send("GET", route + "/" + "X" * 43)).status, 410)
            self.assertEqual((await send("POST", route, json=body)).status, 429)
            device_headers = {"Authorization": f"Bearer {token}"}
            self.assertEqual((await send("GET", base + "/v1/sessions", headers=device_headers)).status, 401)

            inbox = await (await send("GET", local_route, headers=self.headers("a"))).json()
            expected = hashlib.sha256(f"{pin}:{verifier}".encode()).hexdigest()[:12].upper()
            self.assertEqual(inbox["approval"], {"receipt": receipt, "device": "iPhone", "verification": expected})
            self.assertEqual(await (await send("GET", claim)).json(), {"status": "pending"})
            self.assertEqual((await send("POST", admin, headers=self.headers("a"), json=decision)).status, 200)
            self.assertEqual(await (await send("GET", claim)).json(), {"status": "approved"})
            self.assertEqual((await send("POST", admin, headers=self.headers("a"), json=decision)).status, 409)
            self.assertEqual((await send("GET", base + "/v1/sessions", headers=device_headers)).status, 200)
            self.assertNotIn(token.encode(), (self.root / "approval.sqlite3").read_bytes())

            for action, result in [("decline", "declined"), ("cancel", "cancelled")]:
                another = await send("POST", route, json={**body, "verifier": "0" * 64})
                new = (await another.json())["receipt"]
                if action == "cancel":
                    await send("DELETE", route + "/" + new)
                else:
                    await send("POST", local_route + "/" + new, headers=self.headers("a"), json={"accept": False})
                self.assertEqual(await (await send("GET", route + "/" + new)).json(), {"status": result})
            self.assertEqual(len(store.devices()), 1)

    async def test_host_appearance_is_shared_and_persists_for_all_viewers(self):
        route = "/v1/host-appearance"
        appearance = {"title": "VPS Build Host", "color": "violet", "icon": "server.rack"}
        denied = await self.client.post(route, headers=self.headers("b"), json=appearance)
        self.assertEqual(denied.status, 403)
        invalid = await self.client.post(route, headers=self.headers("d"),
                                         json={**appearance, "icon": "invalid"})
        self.assertEqual(invalid.status, 400)
        updated = await self.client.post(route, headers=self.headers("d"), json=appearance)
        self.assertEqual(updated.status, 200, await updated.text())
        self.assertEqual(await updated.json(), appearance)
        await self.client.close()
        await self.start_host()
        for token, allowed in (("a", False), ("c", False), ("d", True)):
            async with self.client.get("/v1/sessions", headers=self.headers(token)) as response:
                inventory = await response.json()
            self.assertEqual(inventory["appearance"], appearance)
            self.assertEqual(inventory["host_name"], appearance["title"])
            self.assertEqual(inventory["may_edit_appearance"], allowed)
            self.assertEqual(inventory["sessions"][0]["name"], "before pairing")

    async def test_sidebar_layout_is_shared_between_devices_and_only_controllers_arrange_it(self):
        route = "/v1/sidebar-layout"
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            empty = (await response.json())["sidebar"]
        self.assertEqual((empty["revision"], empty["folders"], empty["may_edit"]), (0, [], True))
        folder = {"id": "F1", "name": "Work", "color": "teal"}
        body = {"base_revision": 0, "folders": [folder], "membership": {"restore:x": "F1"}, "order": [["folder", "F1"]]}
        self.assertEqual((await self.client.put(route, headers=self.headers("c"), json=body)).status, 403)
        saved = await self.client.put(route, headers=self.headers("a"), json=body)
        self.assertEqual(saved.status, 200, await saved.text())
        self.assertEqual((await saved.json())["revision"], 1)
        stale = await self.client.put(route, headers=self.headers("b"), json={**body, "folders": []})
        self.assertEqual(stale.status, 409)
        self.assertEqual((await stale.json())["folders"], [folder])
        self.assertEqual((await self.client.put(route, headers=self.headers("b"),
                                                json={**body, "base_revision": 1, "folders": [{"id": "x", "name": ""}]})).status, 400)
        await self.client.close()
        await self.start_host()
        for token, may_edit in (("b", True), ("c", False)):
            async with self.client.get("/v1/sessions", headers=self.headers(token)) as response:
                sidebar = (await response.json())["sidebar"]
            self.assertEqual((sidebar["revision"], sidebar["folders"], sidebar["membership"], sidebar["may_edit"]),
                             (1, [folder], {"restore:x": "F1"}, may_edit))
            got = await self.client.get(route, headers=self.headers(token))
            self.assertEqual((await got.json())["revision"], 1)

    async def test_inbox_state_is_shared_revisioned_and_only_controllers_change_it(self):
        route = "/v1/inbox-state"
        key = "restore:abc\x1eapproval\x1e1999000"
        body = {"base_revision": 0, "items": {key: {"state": "done", "at": 5, "by": "iPhone"}}}
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            empty = (await response.json())["inbox"]
        self.assertEqual((empty["revision"], empty["items"], empty["may_edit"]), (0, {}, True))
        self.assertEqual((await self.client.put(route, json=body)).status, 401)
        self.assertEqual((await self.client.put(route, headers=self.headers("c"), json=body)).status, 403)
        saved = await self.client.put(route, headers=self.headers("b"), json=body)
        self.assertEqual(saved.status, 200, await saved.text())
        stale = await self.client.put(route, headers=self.headers("a"), json={**body, "items": {}})
        self.assertEqual(stale.status, 409)
        self.assertIn(key, (await stale.json())["items"])
        self.assertEqual((await self.client.put(route, headers=self.headers("a"),
                                                json={"base_revision": 1, "items": {"x": 1}})).status, 400)
        await self.client.close()
        await self.start_host()
        for token, may_edit in (("a", True), ("c", False)):
            got = await self.client.get(route, headers=self.headers(token))
            document = await got.json()
            self.assertEqual((document["revision"], list(document["items"]), document["may_edit"]), (1, [key], may_edit))

    async def test_the_inventory_says_since_when_a_session_has_waited(self):
        target = await self.context()
        pane = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")
        self.tmux("set-option", "-p", "-t", pane, "@gitkittie_agent_state", f"{int(time.time())}:waiting-for-input:codex")
        began = []
        for _ in range(2):
            async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
                session = (await response.json())["sessions"][0]
            began.append(session["since"]["state:waiting-for-input"])
            await asyncio.sleep(1.1)
        self.assertEqual(began[0], began[1])
        self.assertLessEqual(abs(began[0] - time.time()), 10)

    async def test_inbox_draft_is_for_controllers_and_refuses_unknown_sessions_and_bad_requests(self):
        route = "/v1/inbox-draft"
        target = await self.context()
        self.assertEqual((await self.client.post(route, json=target)).status, 401)
        self.assertEqual((await self.client.post(route, headers=self.headers("c"), json=target)).status, 403)
        self.assertEqual((await self.client.post(route, headers=self.headers("a"), json={"socket": "test"})).status, 400)
        self.assertEqual((await self.client.post(route, headers=self.headers("a"), json={**target, "generation": "old"})).status, 409)
        # A plain shell is no agent, so there is no conversation to draft from and no model is started.
        self.assertEqual((await self.client.post(route, headers=self.headers("a"), json=target)).status, 404)

    async def test_inbox_context_is_for_controllers_and_never_calls_a_model(self):
        route = "/v1/inbox-context"
        target = await self.context()
        self.assertEqual((await self.client.get(route, params=target)).status, 401)
        self.assertEqual((await self.client.get(route, params=target, headers=self.headers("c"))).status, 403)
        self.assertEqual((await self.client.get(route, params={**target, "generation": "old"}, headers=self.headers("a"))).status, 409)
        self.assertEqual((await self.client.get(route, params=target, headers=self.headers("a"))).status, 404)

    async def test_agent_setup_is_for_administrators_and_updates_only_the_chosen_account(self):
        home = self.root / "home"
        work, other = home / ".claude-work", home / ".claude-other"
        for folder in (work, other):
            folder.mkdir(parents=True)
            (folder / ".claude.json").write_text(json.dumps({"oauthAccount": {"organizationName": folder.name[8:]}}))
        (home / "Projects" / "Agents").mkdir(parents=True)
        (home / "Projects" / "Agents" / "AGENTS.md").write_text("# Agents\n")
        tools = self.root / "tools"
        tools.mkdir()
        (tools / "claude").write_text("#!/bin/sh\n")
        (tools / "claude").chmod(0o755)
        for change in (patch("new_sessions.tool_search_path", return_value=str(tools)),):
            change.start()
            self.addCleanup(change.stop)
        self.host.new_sessions.home = home
        route = "/v1/agent-setup"
        request = {"tool": "claude", "account": ".claude-work", "action": "hooks"}
        for token in ("a", "b", "c"):
            async with self.client.post(route, headers=self.headers(token), json=request) as response:
                self.assertEqual(response.status, 403)
        self.assertFalse((work / "settings.json").exists())
        async with self.client.post(route, json=request) as response:
            self.assertEqual(response.status, 401)
        for body in ({**request, "account": ".claude-missing"}, {**request, "tool": "sh"}, {**request, "action": "x"},
                     {**request, "tool": "codex"}, {"tool": "claude"}, []):
            async with self.client.post(route, headers=self.headers("d"), json=body) as response:
                self.assertEqual(response.status, 400, body)
        (other / "settings.json").write_text("[]")
        async with self.client.post(route, headers=self.headers("d"), json={**request, "account": ".claude-other"}) as response:
            self.assertEqual(response.status, 409)
        self.assertEqual((other / "settings.json").read_text(), "[]")
        async with self.client.post(route, headers=self.headers("d"), json=request) as response:
            self.assertEqual(response.status, 200, await response.text())
            account = (await response.json())["agents"][0]["accounts"][1]
        self.assertEqual(account, {"id": ".claude-work", "name": "Work (work)", "hooks": True, "instructions": False,
                                   "usage": False})
        async with self.client.post(route, headers=self.headers("d"), json={**request, "action": "instructions"}) as response:
            self.assertEqual(response.status, 200, await response.text())
            body = await response.json()
        self.assertEqual(body["agents"][0]["accounts"][1]["instructions"], True)
        self.assertEqual(body["agents"][0]["accounts"][0]["instructions"], False)
        self.assertEqual(body["agent_instructions"], {"path": "~/Projects/Agents", "revision": None, "committed_at": None})
        self.assertIn("~/Projects/Agents/AGENTS.md", (work / "CLAUDE.md").read_text())
        self.assertEqual(sorted(path.name for path in other.iterdir()), [".claude.json", "settings.json"])
        for token, setup in (("a", False), ("d", True)):
            async with self.client.get("/v1/sessions", headers=self.headers(token)) as response:
                inventory = await response.json()
            self.assertEqual(inventory["may_setup_agents"], setup)
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            inventory = await response.json()
        self.assertEqual(inventory["agent_instructions"], body["agent_instructions"])
        self.assertEqual(inventory["agents"][0]["accounts"][1], {**account, "instructions": True})

    async def test_paired_devices_see_shared_inventory_changes(self):
        await self.client.close()
        store = PairingStore(self.root / "shared-pairing.sqlite3")
        await self.start_host(pairing=store)
        devices = []
        for name in ("MacBook Air", "iPhone"):
            invite = store.invite("https://terminal.example.test", name, True)
            paired = await self.client.post("/v1/pair", json={"secret": invite["secret"]})
            self.assertEqual(paired.status, 200)
            devices.append({"Authorization": f"Bearer {(await paired.json())['token']}"})

        async def inventory(auth):
            async with self.client.get("/v1/sessions", headers=auth) as response:
                self.assertEqual(response.status, 200)
                return await response.json()

        for current in await asyncio.gather(*(inventory(auth) for auth in devices)):
            self.assertEqual([item["name"] for item in current["sessions"]], ["before pairing"])

        target = await self.context()
        name = {"name": "Website checks"}
        renamed = await self.client.post("/v1/session-name", params=target, headers=devices[0], json=name)
        self.assertEqual(renamed.status, 200)
        appearance = {"title": "Build Mac", "color": "orange", "icon": "laptopcomputer"}
        styled = await self.client.post("/v1/host-appearance", headers=self.headers("d"), json=appearance)
        self.assertEqual(styled.status, 200)
        self.tmux("new-session", "-d", "-s", "new on host", "/bin/sh", "-i")
        pane = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")
        for state, working, done in (("running", 1, 0), ("done", 0, 1)):
            report = f"{int(time.time())}:{state}:codex:{working}:{done}"
            self.tmux("set-option", "-p", "-t", pane, "@gitkittie_agent_state", report)
            for current in await asyncio.gather(*(inventory(auth) for auth in devices)):
                self.assertEqual(current["appearance"], appearance)
                self.assertEqual(current["host_name"], appearance["title"])
                self.assertEqual({item["name"] for item in current["sessions"]}, {name["name"], "new on host"})
                session = next(item for item in current["sessions"] if item["id"] == target["id"])
                self.assertEqual(session["agent_state"], state)
                self.assertEqual(session["subagents_working"], working)
                self.assertEqual(session["subagents_done"], done)

    async def test_session_rename_preserves_identity_and_is_visible_to_other_devices(self):
        create = {"request_id": str(uuid4()), "project": "website", "title": "Original name"}
        response = await self.client.post("/v1/sessions", headers=self.headers("a"), json=create)
        session = (await response.json())["session"]
        target = {key: session[key] for key in ("socket", "id", "generation")}
        name = {"name": "Reported name;"}
        denied = await self.client.post("/v1/session-name", params=target, headers=self.headers("c"), json=name)
        self.assertEqual(denied.status, 403)
        renamed = await self.client.post("/v1/session-name", params=target, headers=self.headers("a"), json=name)
        self.assertEqual(renamed.status, 200, await renamed.text())
        result = await renamed.json()
        self.assertEqual({key: result[key] for key in target}, target)
        self.assertEqual(result["name"], name["name"])
        self.assertEqual(result["backend_name"], session["backend_name"])
        observed = await self.client.get("/v1/sessions", headers=self.headers("b"))
        self.assertTrue(any(other["name"] == name["name"] for other in (await observed.json())["sessions"]))
        replay = await self.client.post("/v1/sessions", headers=self.headers("a"), json=create)
        self.assertEqual((await replay.json())["session"]["name"], name["name"])

        await self.client.close()
        await self.start_host()
        inventory = (await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json())
        self.assertTrue(any(other["name"] == name["name"] for other in inventory["sessions"]))
        subprocess.run(["tmux", "-S", str(self.project_socket), "kill-session", "-t", result["id"]], check=True)
        inventory = (await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json())
        self.assertTrue(any(old["name"] == name["name"] for old in inventory["recoverable"]))

    async def test_close_session_requires_permission_and_preserves_siblings(self):
        target = await self.context()
        self.tmux("new-session", "-d", "-s", "sibling", "/bin/sh", "-i")
        sibling_pid = self.tmux("display-message", "-p", "-t", "sibling", "#{pane_pid}")
        route = "/v1/session-close"
        for token in ("b", "c"):
            denied = await self.client.post(route, params=target, headers=self.headers(token))
            self.assertEqual(denied.status, 403)
        stale = await self.client.post(route, params={**target, "generation": "0.0.0"}, headers=self.headers("a"))
        self.assertEqual(stale.status, 409)
        self.assertIn("before pairing", self.tmux("list-sessions", "-F", "#{session_name}"))
        closed = await self.client.post(route, params=target, headers=self.headers("a"))
        self.assertEqual(closed.status, 200, await closed.text())
        self.assertEqual(self.tmux("list-sessions", "-F", "#{session_name}"), "sibling")
        self.assertEqual(self.tmux("display-message", "-p", "-t", "sibling", "#{pane_pid}"), sibling_pid)
        observed = await self.client.get("/v1/sessions", headers=self.headers("b"))
        self.assertEqual([session["name"] for session in (await observed.json())["sessions"]], ["sibling"])

    async def test_host_owner_can_change_session_access_for_an_existing_pairing(self):
        await self.client.close()
        path = self.root / "close-access.sqlite3"
        existing_token = "aB" * 21 + "z"
        with closing(sqlite3.connect(path)) as database, database:
            database.execute("CREATE TABLE devices (id TEXT PRIMARY KEY, name TEXT NOT NULL, "
                             "token BLOB UNIQUE NOT NULL, control INTEGER NOT NULL)")
            database.execute("INSERT INTO devices VALUES (?, ?, ?, ?)", ("air", "Air", digest(existing_token), True))
        path.chmod(0o600)
        admin = PairingStore(path)
        self.addCleanup(admin.close)
        await self.start_host(pairing=PairingStore(path))
        invite = admin.invite("https://terminal.example.test", "Viewer", False)
        viewer_token = admin.redeem(invite["secret"])
        viewer_id = admin.lookup(viewer_token)[0]
        auth = {"Air": {"Authorization": f"Bearer {existing_token}"},
                "Viewer": {"Authorization": f"Bearer {viewer_token}"}}

        target = await self.context()
        self.tmux("new-session", "-d", "-s", "sibling", "/bin/sh", "-i")
        sibling_pid = self.tmux("display-message", "-p", "-t", "sibling", "#{pane_pid}")

        async def may_close(device):
            async with self.client.get("/v1/sessions", headers=auth[device]) as response:
                self.assertEqual(response.status, 200)
                return (await response.json())["session_close"]

        self.assertFalse(await may_close("Air"))
        self.assertFalse(admin.set_session_access(viewer_id, SessionAccess.RESTART))
        self.assertFalse(await may_close("Viewer"))
        self.assertTrue(admin.set_session_access("air", SessionAccess.CLOSE))
        self.assertTrue(await may_close("Air"))

        sibling_pane = self.tmux("split-window", "-d", "-P", "-F", "#{pane_id}", "-t", target["id"])
        sibling_pane_pid = self.tmux("display-message", "-p", "-t", sibling_pane, "#{pane_pid}")
        request = await self.restart_context(target=target)
        route = "/v1/panes/restart"
        async with self.client.ws_connect("/v1/attach", params=target, headers=auth["Air"]) as attached:
            self.assertFalse((await self.controller(attached, None))["may_restart"])
            denied = await self.client.post(route, json=request, headers=auth["Air"])
            self.assertEqual(denied.status, 403)
            self.assertTrue(admin.set_session_access("air", SessionAccess.RESTART))
            self.assertTrue((await self.controller(attached, None))["may_restart"])
            preview = await self.client.get("/v1/panes", params=target, headers=auth["Air"])
            self.assertEqual(preview.status, 200)
            self.assertTrue(any(pane["id"] == request["pane"] for pane in (await preview.json())["panes"]))
            restarted = await self.client.post(route, json=request, headers=auth["Air"])
            self.assertEqual(restarted.status, 200, await restarted.text())
            result = await restarted.json()
            self.assertEqual(result["state"], "restarted", result)
            self.assertNotEqual(result["pid"], request["pid"])
            self.assertEqual(self.tmux("display-message", "-p", "-t", sibling_pane, "#{pane_pid}"), sibling_pane_pid)
            replay = await self.client.post(route, json=request, headers=auth["Air"])
            self.assertEqual(await replay.json(), result)
            self.assertTrue(admin.set_session_access("air", SessionAccess.CLOSE))
            self.assertFalse((await self.controller(attached, None))["may_restart"])
            denied = await self.client.post(route, json=request, headers=auth["Air"])
            self.assertEqual(denied.status, 403)
            self.assertTrue(await may_close("Air"))

        self.assertTrue(admin.set_session_access("air", SessionAccess.INPUT))
        self.assertFalse(await may_close("Air"))
        denied = await self.client.post("/v1/session-close", params=target, headers=auth["Air"])
        self.assertEqual(denied.status, 403)
        self.assertTrue(admin.set_session_access("air", SessionAccess.CLOSE))
        closed = await self.client.post("/v1/session-close", params=target, headers=auth["Air"])
        self.assertEqual(closed.status, 200, await closed.text())
        self.assertEqual(self.tmux("list-sessions", "-F", "#{session_name}"), "sibling")
        self.assertEqual(self.tmux("display-message", "-p", "-t", "sibling", "#{pane_pid}"), sibling_pid)

    async def test_macos_tmux_settings_remove_inherited_no_color(self):
        from desktop_host import DesktopState, PREVIOUS_TMUX_CONFIG

        state = DesktopState(self.root / "desktop")
        state.tmux_config.write_text(PREVIOUS_TMUX_CONFIG)
        command = ["tmux", "-S", str(state.terminal_socket)]
        self.addCleanup(subprocess.run, [*command, "kill-server"], capture_output=True)
        subprocess.run([*command, "-f", str(state.tmux_config), "new-session", "-d", "-s", "original", "/bin/sh"],
                       env={**os.environ, "NO_COLOR": "1"}, check=True)
        original_pid = subprocess.check_output(
            [*command, "display-message", "-p", "-t", "original", "#{pane_pid}"])
        self.assertIn(b"NO_COLOR=1", subprocess.check_output([*command, "show-environment", "-g"]))
        state.prepare_tmux("tmux")
        self.assertNotIn(b"NO_COLOR=", subprocess.check_output([*command, "show-environment", "-g"]))
        self.assertEqual(original_pid, subprocess.check_output(
            [*command, "display-message", "-p", "-t", "original", "#{pane_pid}"]))
        env_file = self.root / "new-pane-env"
        temporary = shlex.quote(str(env_file.with_suffix(".tmp")))
        receive = f"env > {temporary} && mv {temporary} {shlex.quote(str(env_file))}"
        subprocess.run([*command, "new-session", "-d", "-s", "new", "/bin/sh", "-c", receive], check=True)
        await self.wait_for(env_file)
        self.assertNotIn("NO_COLOR=", env_file.read_text())
        self.assertIn("COLORTERM=truecolor", env_file.read_text())

    async def test_codex_resume_discloses_only_a_verified_live_session_to_its_controller(self):
        target = await self.context()
        route = "/v1/session-codex-resume"
        identity = str(uuid4())
        pane = self.tmux("display-message", "-p", "-t", target["id"], "#{pane_id}")
        report = {"timestamp": int(time.time()), "session": identity, "agent": "codex",
                  "state": "idle", "subagents": []}
        self.tmux("set-option", "-p", "-t", pane, "@gitkittie_agent_state", json.dumps(report))
        async with self.client.ws_connect("/v1/attach", params=target, headers=self.headers("a")) as peer:
            denied = await self.client.get(route, params=target, headers=self.headers("a"))
            self.assertEqual(denied.status, 403)
            await peer.send_json({"type": "take_control"})
            self.assertTrue((await self.controller(peer, "Mac"))["you_control"])
            mismatched = await self.client.get(route, params=target, headers=self.headers("a"))
            self.assertEqual(mismatched.status, 409)
            self.tmux("send-keys", "-t", pane, "sleep 60", "Enter")
            for _ in range(50):
                if self.tmux("display-message", "-p", "-t", pane, "#{pane_current_command}") == "sleep":
                    break
                await asyncio.sleep(.05)
            # Use a long-lived local executable to exercise the pane identity
            # check without requiring any third-party CLI or credentials.
            with patch.dict("terminal_host.AGENT_COMMANDS", {"sleep": "codex"}):
                permitted = await self.client.get(route, params=target, headers=self.headers("a"))
                self.assertEqual(permitted.status, 200, await permitted.text())
                self.assertEqual(await permitted.json(), {"id": identity})
                other = await self.client.get(route, params=target, headers=self.headers("b"))
                self.assertEqual(other.status, 403)
                for invalid in ({**report, "session": "--dangerously-skip-permissions"},
                                {**report, "timestamp": int(time.time()) - 200}):
                    self.tmux("set-option", "-p", "-t", pane, "@gitkittie_agent_state", json.dumps(invalid))
                    self.assertEqual((await self.client.get(route, params=target, headers=self.headers("a"))).status, 409)


    async def test_session_image_uses_the_active_controller_and_private_storage(self):
        target = await self.context()
        route = "/v1/session-image"
        png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMwXvoAAALHAbm6+/tzAAAAAElFTkSuQmCC")
        denied = await self.client.post(route, params=target, headers=self.headers("a"), data=png)
        self.assertEqual(denied.status, 403)
        async with self.client.ws_connect("/v1/attach", params=target, headers=self.headers("a")) as peer:
            await peer.send_json({"type": "take_control"})
            self.assertTrue((await self.controller(peer, "Mac"))["you_control"])
            denied = await self.client.post(route, params=target, headers=self.headers("b"), data=png)
            self.assertEqual(denied.status, 403)
            invalid = await self.client.post(route, params=target, headers=self.headers("a"), data=b"not an image")
            self.assertEqual(invalid.status, 415)
            response = await self.client.post(route, params=target, headers=self.headers("a"), data=png)
            self.assertEqual(response.status, 200, await response.text())
            path = Path((await response.json())["path"])
            self.assertEqual(path.suffix, ".png")
            self.assertEqual(path.read_bytes(), png)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(path.parent.stat().st_mode & 0o777, 0o700)
        await self.client.close()
        self.assertFalse(path.exists())

    async def test_agent_mode_change_needs_input_control_and_reports_the_confirmed_state(self):
        from test_agent_mode import FAKE_AGENT
        script = self.root / "fake-claude.py"
        script.write_text(FAKE_AGENT)
        self.tmux("new-session", "-d", "-x", "100", "-y", "20", "-s", "fake claude", sys.executable, str(script))
        listing = await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json()
        target = next(item for item in listing["sessions"] if item["name"] == "fake claude")
        key = {name: target[name] for name in ("socket", "id", "generation")}
        command = self.tmux("display-message", "-p", "-t", "fake claude", "#{pane_current_command}")
        route = "/v1/session-agent-mode"
        self.host.mode_timing = agent_mode.Timing(settle=0.05, redraw=3, poll=0.02)
        with patch.dict("terminal_host.AGENT_COMMANDS", {command: "claude"}):
            for _ in range(100):
                if "manual mode" in self.tmux("capture-pane", "-p", "-t", "fake claude"):
                    break
                await asyncio.sleep(0.05)
            denied = await self.client.post(route, params=key, headers=self.headers("a"), json={"permission": "plan"})
            self.assertEqual(denied.status, 403)
            async with self.client.ws_connect("/v1/attach", params=key, headers=self.headers("a")) as peer:
                await peer.send_json({"type": "take_control"})
                self.assertTrue((await self.controller(peer, "Mac"))["you_control"])
                other = await self.client.post(route, params=key, headers=self.headers("b"), json={"permission": "plan"})
                self.assertEqual(other.status, 403)
                for invalid in ({}, {"permission": "yolo"}, {"permission": "plan", "extra": 1}, {"model": "no such model"}):
                    refused = await self.client.post(route, params=key, headers=self.headers("a"), json=invalid)
                    self.assertEqual(refused.status, 400, invalid)
                changed = await self.client.post(route, params=key, headers=self.headers("a"), json={"permission": "plan"})
                self.assertEqual(changed.status, 200, await changed.text())
                body = await changed.json()
                self.assertEqual(body["changed"], {"permission": "plan"})
                self.assertEqual((body["session"]["agent_permission"], body["session"]["agent_permission_source"]),
                                 ("plan", "screen"))
                self.assertEqual(body["session"]["agent_model_label"], "Opus 5.5")
                self.assertIn("plan mode on", self.tmux("capture-pane", "-p", "-t", "fake claude"))
                # The bypass mode is not in this agent's cycle: the host says so and leaves the mode as it was.
                bypass = await self.client.post(route, params=key, headers=self.headers("a"), json={"permission": "bypass"})
                self.assertEqual(bypass.status, 409)
                self.assertIn("not part of this session's Shift+Tab cycle", await bypass.text())

    async def test_a_running_agent_joins_and_leaves_a_crew(self):
        self.tmux("new-session", "-d", "-x", "160", "-y", "20", "-s", "crew agent", "cat")
        for _ in range(100):
            command = self.tmux("display-message", "-p", "-t", "crew agent", "#{pane_current_command}")
            if command == "cat":
                break
            await asyncio.sleep(0.05)
        route = "/v1/session-crew"
        with patch.dict("terminal_host.AGENT_COMMANDS", {command: "claude"}), \
                patch("agent_launch.device_name", return_value="pro"):
            listing = await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json()
            target = next(item for item in listing["sessions"] if item["name"] == "crew agent")
            key = {name: target[name] for name in ("socket", "id", "generation")}
            crew = {"role": "master", "board": "Bronto", "members": [{"handle": "codex-vps", "role": "slave"}]}
            for invalid in ({}, {"crew": crew, "leave": "Bronto"}, {"crew": {"role": "boss", "board": "B"}},
                            {"leave": ""}, {"crew": crew, "extra": 1}):
                refused = await self.client.post(route, params=key, headers=self.headers("a"), json=invalid)
                self.assertEqual(refused.status, 400, (invalid, await refused.text()))
            joined = await self.client.post(route, params=key, headers=self.headers("a"), json={"crew": crew})
            self.assertEqual(joined.status, 200, await joined.text())
            for _ in range(50):
                if "/crew master Bronto as claude-pro with codex-vps slave" in self.tmux("capture-pane", "-p", "-t", "crew agent"):
                    break
                await asyncio.sleep(0.05)
            self.assertIn("/crew master Bronto as claude-pro with codex-vps slave",
                          self.tmux("capture-pane", "-p", "-t", "crew agent"))
            # A session Terminal did not start keeps its role, with its handle, in the session list.
            listing = await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json()
            listed = next(item for item in listing["sessions"] if item["name"] == "crew agent")
            self.assertEqual((listed["agent_handle"], listed["crew"]["role"], listed["crew"]["board"]),
                             ("claude-pro", "master", "Bronto"))
            self.assertEqual(listing["device"], "pro")
            # Another device holding input keeps the session to itself.
            async with self.client.ws_connect("/v1/attach", params=key, headers=self.headers("b")) as peer:
                await peer.send_json({"type": "take_control"})
                await self.controller(peer, "iPhone")
                busy = await self.client.post(route, params=key, headers=self.headers("a"), json={"leave": "Bronto"})
                self.assertEqual(busy.status, 409, await busy.text())
            left = await self.client.post(route, params=key, headers=self.headers("a"), json={"leave": "Bronto"})
            self.assertEqual(left.status, 200, await left.text())
            for _ in range(50):
                if "Leave the crew on the Bronto board" in self.tmux("capture-pane", "-p", "-t", "crew agent"):
                    break
                await asyncio.sleep(0.05)
            self.assertIn("Leave the crew on the Bronto board", self.tmux("capture-pane", "-p", "-t", "crew agent"))
            listing = await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json()
            self.assertNotIn("crew", next(item for item in listing["sessions"] if item["name"] == "crew agent"))

    async def test_two_agents_of_one_tool_on_one_device_get_their_own_handles(self):
        for name in ("first claude", "second claude"):
            self.tmux("new-session", "-d", "-x", "160", "-y", "20", "-s", name, "cat")
        for name in ("first claude", "second claude"):
            for _ in range(100):
                if self.tmux("display-message", "-p", "-t", name, "#{pane_current_command}") == "cat":
                    break
                await asyncio.sleep(0.05)
        route = "/v1/session-crew"

        async def key(name):
            listing = await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json()
            item = next(item for item in listing["sessions"] if item["name"] == name)
            return {field: item[field] for field in ("socket", "id", "generation")}, item

        async def screen(name, text):
            for _ in range(50):
                if text in self.tmux("capture-pane", "-p", "-t", name):
                    return True
                await asyncio.sleep(0.05)
            return False

        with patch.dict("terminal_host.AGENT_COMMANDS", {"cat": "claude"}), \
                patch("agent_launch.device_name", return_value="pro"):
            first, _ = await key("first claude")
            second, _ = await key("second claude")
            joined = await self.client.post(route, params=first, headers=self.headers("a"),
                                            json={"crew": {"role": "master", "board": "Bronto"}})
            self.assertEqual(joined.status, 200, await joined.text())
            joined = await self.client.post(route, params=second, headers=self.headers("a"),
                                            json={"crew": {"role": "slave", "board": "Bronto",
                                                           "members": [{"handle": "claude-pro", "role": "master"}]}})
            self.assertEqual(joined.status, 200, await joined.text())
            self.assertTrue(await screen("second claude", "/crew slave Bronto as claude-pro-2 with claude-pro master"))
            _, listed = await key("second claude")
            self.assertEqual((listed["agent_handle"], listed["crew"]["handle"]), ("claude-pro-2", "claude-pro-2"))
            _, listed = await key("first claude")
            self.assertEqual(listed["agent_handle"], "claude-pro")
            # Asked again, a member keeps the handle it has; another board starts from the plain handle.
            again = await self.client.post(route, params=second, headers=self.headers("a"),
                                           json={"crew": {"role": "master", "board": "Bronto"}})
            self.assertEqual((await again.json())["session"]["agent_handle"], "claude-pro-2")
            moved = await self.client.post(route, params=second, headers=self.headers("a"),
                                           json={"crew": {"role": "slave", "board": "Dustwater", "handle": "claude-pro-2"}})
            self.assertEqual((await moved.json())["session"]["agent_handle"], "claude-pro-2")
            # A handle of another device, or one already taken on the board, is not handed out.
            taken = await self.client.post(route, params=second, headers=self.headers("a"),
                                           json={"crew": {"role": "slave", "board": "Bronto", "handle": "claude-pro"}})
            self.assertEqual((await taken.json())["session"]["agent_handle"], "claude-pro-2")
            foreign = await self.client.post(route, params=second, headers=self.headers("a"),
                                             json={"crew": {"role": "slave", "board": "Bronto", "handle": "claude-air"}})
            self.assertEqual((await foreign.json())["session"]["agent_handle"], "claude-pro-2")
            wrong_tool = await self.client.post(route, params=second, headers=self.headers("a"),
                                                json={"crew": {"role": "slave", "board": "Bronto", "handle": "codex-pro"}})
            self.assertEqual(wrong_tool.status, 400)

    async def test_approval_answers_need_input_control_and_the_same_request_on_screen(self):
        import agent_approval
        from test_agent_approval import FAKE_CLAUDE, FIXTURES
        script = self.root / "fake-approval.py"
        script.write_text(FAKE_CLAUDE)
        self.tmux("new-session", "-d", "-x", "120", "-y", "40", "-s", "fake approval",
                  sys.executable, str(script), str(FIXTURES / "claude-bash.txt"))
        # Attaching a viewer must not re-wrap the fake agent's fixed screen; real agents redraw themselves.
        self.tmux("set-option", "-w", "-t", "fake approval", "window-size", "manual")
        command = self.tmux("display-message", "-p", "-t", "fake approval", "#{pane_current_command}")
        route = "/v1/session-approval"
        self.host.mode_timing = agent_mode.Timing(settle=0.05, redraw=3, poll=0.02)
        with patch.dict("terminal_host.AGENT_COMMANDS", {command: "claude"}):
            for _ in range(100):
                if "Do you want" in self.tmux("capture-pane", "-p", "-t", "fake approval"):
                    break
                await asyncio.sleep(0.05)
            listing = await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json()
            target = next(item for item in listing["sessions"] if item["name"] == "fake approval")
            key = {name: target[name] for name in ("socket", "id", "generation")}
            request = target["pending_approval"]
            self.assertEqual((request["agent"], request["tool"]), ("claude", "Bash"))
            self.assertEqual(request["detail"], "mkdir -p out && echo hello > out/a.txt")
            self.assertEqual([choice["kind"] for choice in request["choices"]], ["allow", "allow_always", "deny"])
            answer = {"approval_id": request["id"], "choice": "1"}
            denied = await self.client.post(route, params=key, headers=self.headers("a"), json=answer)
            self.assertEqual(denied.status, 403)
            async with self.client.ws_connect("/v1/attach", params=key, headers=self.headers("a")) as peer:
                await peer.send_json({"type": "take_control"})
                self.assertTrue((await self.controller(peer, "Mac"))["you_control"])
                other = await self.client.post(route, params=key, headers=self.headers("b"), json=answer)
                self.assertEqual(other.status, 403)
                for invalid in ({}, {"approval_id": request["id"]}, {**answer, "extra": 1}, {**answer, "choice": "0"},
                                {**answer, "approval_id": "not-an-id"}, {**answer, "choice": 1}):
                    refused = await self.client.post(route, params=key, headers=self.headers("a"), json=invalid)
                    self.assertEqual(refused.status, 400, invalid)
                # A note belongs to a denial only.
                refused = await self.client.post(route, params=key, headers=self.headers("a"), json={**answer, "note": "hi"})
                self.assertEqual(refused.status, 400, await refused.text())
                # A request the user did not see is refused, and the dialog is untouched.
                stale = await self.client.post(route, params=key, headers=self.headers("a"),
                                               json={**answer, "approval_id": "0" * 16})
                self.assertEqual(stale.status, 409)
                self.assertIn("no longer on the screen", await stale.text())
                self.assertIn("Do you want", self.tmux("capture-pane", "-p", "-t", "fake approval"))
                unoffered = await self.client.post(route, params=key, headers=self.headers("a"), json={**answer, "choice": "3"})
                self.assertEqual(unoffered.status, 400)
                done = await self.client.post(route, params=key, headers=self.headers("a"),
                                              json={"approval_id": request["id"], "choice": "4", "note": "use ls instead"})
                self.assertEqual(done.status, 200, await done.text())
                body = await done.json()
                self.assertIsNone(body["session"]["pending_approval"])
                self.assertIn("answered with note: use ls instead", self.tmux("capture-pane", "-p", "-t", "fake approval"))
                again = await self.client.post(route, params=key, headers=self.headers("a"), json=answer)
                self.assertEqual(again.status, 409)

    async def test_question_answers_open_the_panel_and_need_input_control(self):
        import agent_question
        from test_agent_question import FAKE_CODEX, FIXTURES
        script = self.root / "fake-codex.py"
        script.write_text(FAKE_CODEX)
        self.tmux("new-session", "-d", "-x", "120", "-y", "40", "-s", "fake questions",
                  sys.executable, str(script), str(FIXTURES))
        self.tmux("set-option", "-w", "-t", "fake questions", "window-size", "manual")
        command = self.tmux("display-message", "-p", "-t", "fake questions", "#{pane_current_command}")
        route = "/v1/session-questions"
        self.host.mode_timing = agent_mode.Timing(settle=0.05, redraw=3, poll=0.02)
        with patch.dict("terminal_host.AGENT_COMMANDS", {command: "codex"}):
            for _ in range(100):
                if "to answer" in self.tmux("capture-pane", "-p", "-t", "fake questions"):
                    break
                await asyncio.sleep(0.05)
            async def listed():
                listing = await (await self.client.get("/v1/sessions", headers=self.headers("a"))).json()
                return next(item for item in listing["sessions"] if item["name"] == "fake questions")
            target = await listed()
            key = {name: target[name] for name in ("socket", "id", "generation")}
            pending = target["pending_questions"]
            self.assertEqual((pending["agent"], pending["panel"], pending["count"]), ("codex", "closed", 2))
            body = {"pending_id": pending["id"], "action": "open"}
            self.assertEqual((await self.client.post(route, params=key, headers=self.headers("a"), json=body)).status, 403)
            async with self.client.ws_connect("/v1/attach", params=key, headers=self.headers("a")) as peer:
                await peer.send_json({"type": "take_control"})
                self.assertTrue((await self.controller(peer, "Mac"))["you_control"])
                self.assertEqual((await self.client.post(route, params=key, headers=self.headers("b"), json=body)).status, 403)
                for invalid in ({}, {"pending_id": pending["id"]}, {**body, "extra": 1}, {**body, "action": "nope"},
                                {**body, "pending_id": "bad"}, {**body, "choice": 1}, {"pending_id": pending["id"], "action": "answer", "choice": "1"}):
                    refused = await self.client.post(route, params=key, headers=self.headers("a"), json=invalid)
                    self.assertEqual(refused.status, 400, invalid)
                stale = await self.client.post(route, params=key, headers=self.headers("a"), json={**body, "pending_id": "0" * 16})
                self.assertEqual(stale.status, 409)
                self.assertIn("no longer on the screen", await stale.text())
                self.assertIn("to answer", self.tmux("capture-pane", "-p", "-t", "fake questions"))
                opened = await self.client.post(route, params=key, headers=self.headers("a"), json=body)
                self.assertEqual(opened.status, 200, await opened.text())
                panel = (await opened.json())["session"]["pending_questions"]
                self.assertEqual((panel["panel"], panel["position"], panel["questions"][0]["text"]), ("open", 1, "Pick a colour"))
                self.assertEqual(panel["questions"][0]["options"], ["Red", "Green", "Blue"])
                answered = await self.client.post(route, params=key, headers=self.headers("a"),
                                                  json={"pending_id": panel["id"], "action": "answer", "choice": 2})
                self.assertEqual(answered.status, 200, await answered.text())
                second = (await answered.json())["session"]["pending_questions"]
                self.assertEqual(second["questions"][0]["text"], "Your name?")
                done = await self.client.post(route, params=key, headers=self.headers("a"),
                                              json={"pending_id": second["id"], "action": "answer", "text": "Bob"})
                self.assertEqual(done.status, 200, await done.text())
                self.assertIsNone((await done.json())["session"]["pending_questions"])

    async def test_device_stats_require_pairing(self):

        response = await self.client.get("/v1/sessions")
        self.assertEqual(response.status, 401)
        response = await self.client.get("/v1/sessions", headers=self.headers("c"))
        self.assertEqual(response.status, 200)
        stats = (await response.json())["device_stats"]
        self.assertIn(stats["platform"], ("macOS", "Linux"))
        self.assertGreaterEqual(stats["uptime_seconds"], 0)
        self.assertGreaterEqual(stats["load_one_minute"], 0)
        self.assertGreater(stats["memory_bytes"], 0)
        self.assertLessEqual(stats["memory_available_bytes"], stats["memory_bytes"])
        self.assertEqual(stats["terminal_host"]["protocol"], host_version.PROTOCOL)
        self.assertEqual(stats["terminal_host"]["build"], host_version.project_versions()["build"])

    async def test_attach_claims_input_only_when_free_and_authorized(self):
        target = await self.context()
        auto = {"type": "take_control_if_free"}
        view = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("c"))
        await view.send_json(auto)
        self.assertFalse((await self.controller(view, None))["you_control"])
        phone = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("b"))
        await phone.send_json({"type": "take_control"})
        self.assertTrue((await self.controller(phone, "iPhone"))["you_control"])

        local = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("a"))
        await local.send_json(auto)
        self.assertFalse((await self.controller(local, "iPhone"))["you_control"])
        await phone.close()
        self.assertFalse((await self.controller(local, None))["you_control"])
        await local.close()

        local = await self.client.ws_connect("/v1/attach", params=target, headers=self.headers("a"))
        await local.send_json(auto)
        self.assertTrue((await self.controller(local, "Mac"))["you_control"])
        await local.send_bytes(f"touch {self.root / 'local-input'}\r".encode())
        await self.wait_for(self.root / "local-input")
        await local.close()
        await view.close()

    async def restart_context(self, *, target=None, pane_id=None):
        target = target or await self.context()
        response = await self.client.get("/v1/panes", params=target, headers=self.headers("a"))
        self.assertEqual(response.status, 200, await response.text())
        menu = await response.json()
        pane = next((pane for pane in menu["panes"] if pane["id"] == pane_id), menu["panes"][0])
        return {
            "request_id": str(uuid4()), "socket": target["socket"], "session": target["id"],
            "generation": target["generation"], "pane": pane["id"], "pid": pane["pid"],
            "directory": pane["directory"], "shell": menu["shell"], "exited_at": pane["exited_at"],
            "program": pane["program"],
        }

    async def restart(self, request, token="a", expected=200):
        response = await self.client.post("/v1/panes/restart", json=request, headers=self.headers(token))
        self.assertEqual(response.status, expected, await response.text())
        if expected == 200:
            return await response.json()

    async def test_restart_is_pane_scoped_and_idempotent(self):
        target = await self.context()
        sibling = self.tmux("split-window", "-d", "-P", "-F", "#{pane_id}", "-t", target["id"])
        sibling_pid = self.tmux("display-message", "-p", "-t", sibling, "#{pane_pid}")
        request = await self.restart_context(target=target)
        self.assertNotEqual(request["pane"], sibling)
        status = f"/v1/panes/restart/{request['request_id']}"
        missing = await self.client.get(status, headers=self.headers("a"))
        self.assertEqual((await missing.json())["state"], "unrecorded")
        await self.restart(request, token="c", expected=403)
        await self.restart(request, token="b", expected=403)
        self.assertEqual(self.tmux("display-message", "-p", "-t", request["pane"], "#{pane_pid}"),
                         str(request["pid"]))
        result = await self.restart(request)
        self.assertEqual(result["state"], "restarted", result)
        self.assertNotEqual(result["pid"], request["pid"])
        self.assertEqual(self.tmux("display-message", "-p", "-t", sibling, "#{pane_pid}"), sibling_pid)
        self.assertEqual(await self.restart(request), result)
        await self.client.close()
        await self.start_host()
        self.assertEqual(await self.restart(request), result)
        stored = await self.client.get(status, headers=self.headers("a"))
        self.assertEqual(await stored.json(), result)
        other = await self.client.get(status, headers=self.headers("d"))
        self.assertEqual((await other.json())["state"], "unrecorded")
        self.assertEqual(self.tmux("display-message", "-p", "-t", request["pane"], "#{pane_pid}"),
                         str(result["pid"]))
        stale = await self.restart({**request, "request_id": str(uuid4())})
        self.assertEqual(stale["state"], "failed")
        self.assertIn("different process", stale["message"])

    async def test_force_requires_a_matching_graceful_attempt(self):
        target = await self.context()
        marker = self.root / "signal-ready"
        pane = self.tmux("split-window", "-d", "-P", "-F", "#{pane_id}", "-t", target["id"],
                         "/bin/sh", "-c", f"trap '' HUP; touch {marker}; while :; do sleep 1; done")
        await self.wait_for(marker)
        request = await self.restart_context(target=target, pane_id=pane)
        forced = {**request, "request_id": str(uuid4()), "force_after": request["request_id"]}
        await self.restart(forced, expected=409)
        first = await self.restart(request)
        self.assertEqual(first["state"], "waiting", first)
        self.assertEqual(self.tmux("display-message", "-p", "-t", pane, "#{pane_pid}"), str(request["pid"]))
        result = await self.restart(forced)
        self.assertEqual(result["state"], "restarted", result)
        self.assertNotEqual(result["pid"], request["pid"])
        self.assertEqual(await self.restart(forced), result)

    async def test_failed_shell_launch_leaves_the_pane_available(self):
        target = await self.context()
        self.tmux("set-option", "-t", target["id"], "default-shell", shutil.which("true") or "/usr/bin/true")
        request = await self.restart_context(target=target)
        failed = await self.restart(request)
        self.assertEqual(failed["state"], "failed", failed)
        self.assertIn("did not stay running", failed["message"])
        self.assertEqual(self.tmux("display-message", "-p", "-t", request["pane"], "#{pane_dead}"), "1")
        self.tmux("set-option", "-t", target["id"], "default-shell", "/bin/sh")
        relaunch = await self.restart_context(target=target, pane_id=request["pane"])
        recovered = await self.restart(relaunch)
        self.assertEqual(recovered["state"], "restarted", recovered)

    async def test_folder_picker_and_launch_stay_inside_project_grant(self):
        child = self.project_dir / "A folder"
        child.mkdir()
        (self.project_dir / "outside").symlink_to(self.root, target_is_directory=True)
        url = "/v1/session-directories"
        async with self.client.get(url, params={"project": "website"}, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200)
            self.assertEqual((await response.json())["folders"], [child.name])
        async with self.client.get(url, params={"project": "website", "path": str(self.root)},
                                   headers=self.headers("a")) as response:
            self.assertEqual(response.status, 403)
        async with self.client.get(url, params={"project": "website"}, headers=self.headers("c")) as response:
            self.assertEqual(response.status, 403)
        request = {"request_id": str(uuid4()), "project": "website", "title": "Child shell"}
        async with self.client.post("/v1/sessions", json={**request, "directory": str(self.project_dir / "outside")},
                                    headers=self.headers("a")) as response:
            self.assertEqual(response.status, 403)
        async with self.client.post("/v1/sessions", json={**request, "directory": str(child)},
                                    headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200)
            created = (await response.json())["session"]
        path = subprocess.check_output(
            ["tmux", "-S", str(self.project_socket), "display-message", "-p", "-t", created["id"], "#{pane_current_path}"],
            text=True).strip()
        self.assertEqual(path, str(child.resolve()))
        async with self.client.post("/v1/sessions", json={**request, "directory": str(self.project_dir)},
                                    headers=self.headers("a")) as response:
            self.assertEqual(response.status, 409)

    async def test_agent_usage_is_served_to_devices_that_may_see_agents(self):
        home = self.root / "home"
        work = home / ".claude-work"
        work.mkdir(parents=True)
        (work / ".claude.json").write_text(json.dumps({"oauthAccount": {"emailAddress": "me@example.com",
                                                                        "planDisplayName": "Max 5x"}}))
        now = int(time.time())
        claude_usage.record(work, {"rate_limits": {"five_hour": {"used_percentage": 30, "resets_at": now + 3600}}}, now)
        tools = self.root / "tools"
        tools.mkdir()
        change = patch("new_sessions.tool_search_path", return_value=str(tools))
        change.start()
        self.addCleanup(change.stop)
        self.host.new_sessions.home = home
        async with self.client.get("/v1/agent-usage") as response:
            self.assertEqual(response.status, 401)
        async with self.client.get("/v1/agent-usage", headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200)
            body = await response.json()
        self.assertEqual([(entry["title"], entry["state"], entry["plan"], entry["windows"][0]["used_percent"])
                          for entry in body["accounts"]], [("Claude Work", "ok", "Max 5x", 30)])
        self.assertEqual(body["accounts"][0]["email"], "me@example.com")
        self.assertNotIn("organizationName", json.dumps(body))
        async with self.client.get("/v1/agent-usage", headers=self.headers("c")) as response:
            self.assertEqual((await response.json())["accounts"], [])

    async def test_agent_stats_are_served_to_devices_that_may_see_agents(self):
        home = self.root / "home"
        folder = home / ".claude-work" / "projects" / "-demo"
        folder.mkdir(parents=True)
        shutil.copy(Path(__file__).parent / "fixtures" / "stats_claude_session.jsonl",
                    folder / "11111111-1111-4111-8111-111111111111.jsonl")
        self.host.new_sessions.home = home
        async with self.client.get("/v1/agent-stats") as response:
            self.assertEqual(response.status, 401)
        async with self.client.get("/v1/agent-stats", params={"days": "0"}, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 400)
        async with self.client.get("/v1/agent-stats", params={"days": "365"}, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200)
            body = await response.json()
        self.assertTrue(body["complete"])
        self.assertEqual({row["account_title"] for row in body["days"]}, {"Claude Work"})
        self.assertEqual(body["sessions"][0]["id"], "11111111-1111-4111-8111-111111111111")
        self.assertFalse(body["sessions"][0]["live"])
        self.assertIn("device", body)
        async with self.client.get("/v1/agent-stats", headers=self.headers("c")) as response:
            self.assertEqual((await response.json())["sessions"], [])

    async def test_agent_starts_with_the_chosen_settings_and_leaves_its_shell(self):
        home = self.root / "home"
        (home / ".fake-work").mkdir(parents=True)
        (home / ".fake-work" / "auth.json").write_text("{}")
        (home / ".fake").mkdir()
        tools = self.root / "tools"
        tools.mkdir()
        seen = self.root / "agent-arguments"
        program = tools / "gkt-test-agent"
        program.write_text(f'#!/bin/sh\nprintf "%s\\n" "$FAKE_HOME" "$@" > {shlex.quote(str(seen))}\n')
        program.chmod(0o755)
        agent = agent_launch.Agent("gkt-test-agent", "FAKE_HOME", ".fake", ("small",), {"plan": ("--mode", "plan")})
        search = f"{tools}{os.pathsep}{os.environ['PATH']}"
        for change in (patch.dict(agent_launch.AGENTS, {"test": agent}, clear=True),
                       patch.object(agent_launch, "login_shell", return_value="/bin/sh"),
                       patch("new_sessions.tool_search_path", return_value=search),
                       patch.dict(os.environ, {"PATH": search})):
            change.start()
            self.addCleanup(change.stop)
        self.host.new_sessions.home = home
        self.addCleanup(subprocess.run, ["tmux", "-S", str(self.project_socket), "kill-server"], capture_output=True)

        for token, expected in [("a", [{"id": "test", "models": ["small"], "permissions": ["plan"],
                                        "accounts": [{"id": ".fake-work", "name": "Work", "hooks": None, "instructions": None, "usage": None}]}]),
                               ("c", [])]:
            async with self.client.get("/v1/sessions", headers=self.headers(token)) as response:
                self.assertEqual((await response.json())["agents"], expected)

        request = {"request_id": str(uuid4()), "project": "website", "title": "Agent"}
        choice = {"tool": "test", "model": "small", "permissions": "plan", "account": ".fake-work"}
        refused = [({**request, "agent": {**choice, "model": "small; touch x"}}, "a", 400),
                   ({**request, "agent": {**choice, "permissions": "bypass"}}, "a", 400),
                   ({**request, "agent": {**choice, "account": ".fake"}}, "a", 400),
                   ({**request, "agent": {**choice, "tool": "claude"}}, "a", 400),
                   ({**request, "agent": choice, "replaces": uuid4().hex}, "a", 400),
                   ({**request, "agent": choice}, "c", 403)]
        for payload, token, status in refused:
            async with self.client.post("/v1/sessions", json=payload, headers=self.headers(token)) as response:
                self.assertEqual(response.status, status, await response.text())
        self.assertFalse(seen.exists())

        async with self.client.post("/v1/sessions", json={**request, "agent": choice}, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200, await response.text())
            created = await response.json()
        self.assertEqual(created["state"], "created", created)
        await self.wait_for(seen)
        for _ in range(100):
            if seen.read_text().count("\n") == 5:
                break
            await asyncio.sleep(0.05)
        self.assertEqual(seen.read_text().splitlines(), [str(home / ".fake-work"), "--model", "small", "--mode", "plan"])
        # The agent has exited. Its session keeps running a shell.
        await asyncio.sleep(0.3)
        alive = subprocess.check_output(["tmux", "-S", str(self.project_socket), "list-sessions", "-F", "#{session_id}"],
                                        text=True).split()
        self.assertEqual(alive, [created["session"]["id"]])
        async with self.client.post("/v1/sessions", json={**request, "agent": choice}, headers=self.headers("a")) as response:
            self.assertEqual(await response.json(), created)
        async with self.client.post("/v1/sessions", json=request, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 409)

    async def test_launch_project_shell_on_an_empty_socket_and_reconnect(self):
        payload = {"request_id": str(uuid4()), "project": "website", "title": "Build the website;"}
        denied = await self.client.post("/v1/sessions", json=payload, headers=self.headers("b"))
        self.assertEqual(denied.status, 403)
        for token, projects in [("a", ["website"]), ("b", [])]:
            async with self.client.get("/v1/sessions", headers=self.headers(token)) as response:
                self.assertEqual([item["id"] for item in (await response.json())["projects"]], projects)

        async def launch():
            async with self.client.post("/v1/sessions", json=payload, headers=self.headers("a")) as response:
                self.assertEqual(response.status, 200, await response.text())
                return await response.json()

        first, second = await asyncio.gather(launch(), launch())
        self.assertEqual(first, second)
        self.assertEqual(first["state"], "created", first)
        created = first["session"]
        self.assertEqual(created["name"], payload["title"])
        self.assertEqual(created["project"], "website")

        def project_tmux(*args):
            return subprocess.check_output(["tmux", "-S", str(self.project_socket), *args], text=True).strip()

        self.addCleanup(project_tmux, "kill-server")
        original = project_tmux("display-message", "-p", "-t", created["id"], "#{pane_pid}")
        self.assertEqual(project_tmux("display-message", "-p", "-t", created["id"], "#{pane_current_path}"),
                         str(self.project_dir.resolve()))
        self.assertEqual(project_tmux("list-sessions", "-F", "#{session_id}"), created["id"])
        await self.client.close()
        await self.start_host()
        self.assertEqual(await launch(), first)
        reconnect = await self.client.ws_connect("/v1/attach",
                                                 params={key: created[key] for key in ("socket", "id", "generation")},
                                                 headers=self.headers("a"))
        await self.controller(reconnect, None)
        await reconnect.close()
        self.assertEqual(project_tmux("display-message", "-p", "-t", created["id"], "#{pane_pid}"), original)

        source = payload["request_id"].replace("-", "")
        replacement = {**payload, "request_id": str(uuid4()), "replaces": source}
        still_running = await self.client.post("/v1/sessions", json=replacement, headers=self.headers("a"))
        self.assertEqual(still_running.status, 409)
        project_tmux("kill-server")
        await self.client.close()
        # Simulate the process stopping after the replacement was reserved
        # in SQLite and before the host could ask tmux to launch it.
        interrupted_id = uuid4()
        db = sqlite3.connect(self.root / "restarts.sqlite3")
        try:
            with db:
                db.execute("INSERT INTO new_sessions (id, owner, project, socket, label, replaces) VALUES (?, ?, ?, ?, ?, ?)",
                           (interrupted_id.hex, "Mac", "website", "project", payload["title"], source))
        finally:
            db.close()
        await self.start_host()
        for token, expected in [("a", [{"id": source, "project": "website", "name": payload["title"],
                                          "last_used_at": created["last_used_at"]}]), ("b", [])]:
            async with self.client.get("/v1/sessions", headers=self.headers(token)) as response:
                inventory = await response.json()
                self.assertEqual(inventory["recoverable"], expected)
                self.assertNotIn(created, inventory["sessions"])
        interrupted = await self.client.post("/v1/sessions", json={**replacement, "request_id": str(interrupted_id)},
                                             headers=self.headers("a"))
        self.assertEqual((await interrupted.json())["state"], "interrupted")
        self.assertEqual(await launch(), first)
        self.assertEqual((await self.client.post("/v1/sessions", json=replacement, headers=self.headers("b"))).status, 403)
        competing = {**replacement, "request_id": str(uuid4())}
        outcomes = await asyncio.gather(*(self.client.post("/v1/sessions", json=data, headers=self.headers("a"))
                                          for data in (replacement, competing)))
        self.assertCountEqual([response.status for response in outcomes], [200, 409])
        fresh = await next(response for response in outcomes if response.status == 200).json()
        self.assertEqual(fresh["state"], "created", fresh)
        self.assertNotEqual(fresh["session"]["generation"], created["generation"])
        self.assertNotEqual(project_tmux("display-message", "-p", "#{pane_pid}"), original)
        self.assertEqual(project_tmux("list-sessions", "-F", "#{session_id}"), fresh["session"]["id"])
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            self.assertEqual((await response.json())["recoverable"], [])

    async def test_session_matches_are_exact_and_authorized(self):
        folder = self.project_dir / "a folder, with spaces"
        folder.mkdir()
        other = self.project_dir / "different"
        other.mkdir()
        for title, path in [("Existing shell", folder), ("Unrelated shell", other)]:
            payload = {"request_id": str(uuid4()), "project": "website", "title": title,
                       "directory": str(path.resolve())}
            async with self.client.post("/v1/sessions", json=payload, headers=self.headers("a")) as response:
                self.assertEqual(response.status, 200, await response.text())
        self.addCleanup(subprocess.run, ["tmux", "-S", str(self.project_socket), "kill-server"], capture_output=True)

        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            inventory = await response.json()
            self.assertEqual(inventory["recent_folders"], [
                {"project": "website", "directory": str(other.resolve())},
                {"project": "website", "directory": str(folder.resolve())},
            ])
        async with self.client.get("/v1/sessions", headers=self.headers("b")) as response:
            self.assertEqual((await response.json())["recent_folders"], [])

        params = {"project": "website", "path": str(folder.resolve())}
        async with self.client.get("/v1/session-matches", params=params, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200, await response.text())
            matches = await response.json()
            self.assertEqual([item["session"]["name"] for item in matches], ["Existing shell"])
            self.assertGreater(matches[0]["created_at"], time.time() - 60)
        async with self.client.get("/v1/session-matches", params=params, headers=self.headers("b")) as response:
            self.assertEqual(response.status, 403)

    async def test_managed_sessions_can_be_restored_after_mac_reboot(self):
        await self.client.close()
        await self.start_host(boot_id="before-reboot")
        child = self.project_dir / "work"
        child.mkdir()

        async def start(title, **kwargs):
            request = {"request_id": str(uuid4()), "project": "website", "title": title, **kwargs}
            async with self.client.post("/v1/sessions", json=request, headers=self.headers("a")) as response:
                self.assertEqual(response.status, 200, await response.text())
                return request["request_id"].replace("-", ""), (await response.json())["session"]

        def project_tmux(*args):
            return subprocess.check_output(["tmux", "-S", str(self.project_socket), *args], text=True).strip()

        socket_cleanup = self.project_socket
        self.addCleanup(subprocess.run, ["tmux", "-S", str(socket_cleanup), "kill-server"], capture_output=True)
        identity, original = await start("Original", directory=str(child.resolve()))
        target = {key: original[key] for key in ("socket", "id", "generation")}
        async with self.client.post("/v1/session-name", params=target, json={"name": "Renamed"},
                                    headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200, await response.text())
        closed_id, closed = await start("Closed on purpose")
        params = {key: closed[key] for key in ("socket", "id", "generation")}
        async with self.client.post("/v1/session-close", params=params, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200, await response.text())

        async def recoverable(token="a"):
            async with self.client.get("/v1/sessions", headers=self.headers(token)) as response:
                self.assertEqual(response.status, 200, await response.text())
                return {row["id"]: row for row in (await response.json())["recoverable"]}

        await self.client.close()
        await self.start_host(boot_id="before-reboot")
        self.assertNotIn(identity, await recoverable())
        project_tmux("kill-server")
        await self.client.close()
        await self.start_host(boot_id="after-reboot")
        candidates = await recoverable()
        self.assertEqual(candidates[identity], {"id": identity, "project": "website", "name": "Renamed",
                                               "directory": str(child.resolve()), "interrupted_by_reboot": True,
                                               "last_used_at": original["last_used_at"]})
        self.assertNotIn("interrupted_by_reboot", candidates[closed_id])
        self.assertEqual(await recoverable("b"), {})
        _, restored = await start("Renamed", replaces=identity)
        self.assertNotEqual(restored["generation"], original["generation"])
        self.assertEqual(project_tmux("display-message", "-p", "-t", restored["id"], "#{pane_current_path}"),
                         str(child.resolve()))
        self.assertNotIn(identity, await recoverable())

    async def test_managed_recovery_resumes_verified_codex_after_host_restart(self):
        compiler = shutil.which("cc")
        if not compiler:
            self.skipTest("A C compiler is needed for the foreground Codex fixture.")
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        fixture = self.root / "codex.c"
        fixture.write_text(
            '#include <stdio.h>\n#include <stdlib.h>\n'
            'int main(int argc, char **argv) {\n'
            '  if ((argc != 3 && argc != 4) || !getenv("CODEX_HOME")) return 1;\n'
            '  FILE *marker = fopen("codex-arguments", "w");\n'
            '  if (!marker) return 1;\n'
            '  fprintf(marker, "%s\\n%s\\n%s\\n", argv[1], argv[2], getenv("CODEX_HOME"));\n'
            '  if (argc == 4) fprintf(marker, "%s\\n", argv[3]);\n'
            '  fclose(marker);\n'
            '  return getchar() == EOF;\n'
            '}\n')
        binary = bin_dir / "codex"
        subprocess.run([compiler, str(fixture), "-o", str(binary)], check=True)
        codex_home = self.root / "Codex account"
        codex_home.mkdir()
        thread = str(uuid4())
        directory = self.project_dir / "original working directory"
        directory.mkdir()
        request = {"request_id": str(uuid4()), "project": "website", "title": "Codex conversation",
                   "directory": str(directory)}
        async with self.client.post("/v1/sessions", json=request, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200, await response.text())
            original = (await response.json())["session"]
        tmux = ["tmux", "-S", str(self.project_socket)]
        self.addCleanup(subprocess.run, [*tmux, "kill-server"], capture_output=True)
        subprocess.run([*tmux, "respawn-pane", "-k", "-t", original["id"], "/usr/bin/env",
                        f"CODEX_HOME={codex_home}", str(binary), "resume", thread], check=True)
        marker = directory / "codex-arguments"
        await self.wait_for(marker)
        target = {key: original[key] for key in ("socket", "id", "generation")}
        async with self.client.post("/v1/session-close", params=target, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200, await response.text())
        marker.unlink()
        await self.client.close()
        await self.start_host()
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            candidates = (await response.json())["recoverable"]
            self.assertEqual(len(candidates), 1)
            self.assertTrue(candidates[0]["resumes_codex"])
            self.assertGreaterEqual(candidates[0]["last_used_at"], original["last_used_at"])
            self.assertNotIn(thread, str(candidates))
        replacement = {"request_id": str(uuid4()), "project": "website", "title": request["title"],
                       "replaces": request["request_id"]}
        with patch("new_sessions.tool_search_path", return_value=f"{bin_dir}:/usr/bin:/bin"):
            async with self.client.post("/v1/sessions", json=replacement, headers=self.headers("a")) as response:
                self.assertEqual(response.status, 200, await response.text())
                self.assertEqual((await response.json())["state"], "created")
        await self.wait_for(marker)
        self.assertEqual(marker.read_text().splitlines(), ["resume", thread, str(codex_home.resolve()), "--no-alt-screen"])

    async def test_home_shell_grant_works_without_a_project_file(self):
        await self.client.close()
        await self.start_host(home_shell=True)
        for token, expected in [("a", [{"id": "@home", "name": "Home Folder",
                                        "directory": str(Path.home().resolve())}]), ("b", [])]:
            async with self.client.get("/v1/sessions", headers=self.headers(token)) as response:
                self.assertEqual((await response.json())["projects"], expected)
        payload = {"request_id": str(uuid4()), "project": "@home", "title": "Home shell"}
        async with self.client.post("/v1/sessions", json=payload, headers=self.headers("b")) as response:
            self.assertEqual(response.status, 403)
        async with self.client.post("/v1/sessions", json=payload, headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200, await response.text())
            session = (await response.json())["session"]
        self.assertEqual(session["socket"], "test")
        self.assertEqual(session["project"], "@home")
        directory = self.tmux("display-message", "-p", "-t", session["id"], "#{pane_current_path}")
        self.assertEqual(directory, str(Path.home().resolve()))

    async def test_delegated_build_snapshot_replay_and_cancellation(self):
        def git(*args):
            return subprocess.check_output(["git", "-c", "commit.gpgsign=false",
                                            "-C", str(self.project_dir), *args], text=True).strip()

        git("init", "-q")
        git("config", "user.name", "Terminal Test")
        git("config", "user.email", "terminal@example.test")
        (self.project_dir / "tracked.txt").write_text("committed\n")
        git("add", "tracked.txt")
        revision = git("commit-tree", git("write-tree"), "-m", "Approved fixture")
        git("update-ref", "HEAD", revision)
        (self.project_dir / "tracked.txt").write_text("dirty original\n")
        (self.project_dir / "selected.txt").write_text("snapshot\n" + "selected line of the snapshot\n" * 900)
        git("add", "selected.txt")
        patch = subprocess.check_output(["git", "-C", str(self.project_dir), "diff", "--cached", "--binary", "HEAD"])
        git("reset", "-q", "HEAD", "--", "selected.txt")
        profiles = {
            ("website", "check"): JobProfile(("/bin/sh", "-ec",
                "test \"$(cat tracked.txt)\" = committed; test \"$(head -1 selected.txt)\" = snapshot; "
                "test -z \"${SSH_AUTH_SOCK:-}\"; printf 'built\\n' > output.txt"), revision, True),
            ("website", "hold"): JobProfile(("/bin/sh", "-c", "sleep 30"), revision, False),
        }
        await self.client.close()
        await self.start_host(profiles, relative_jobs=True)

        async def submit(payload, token="a", expected=202):
            async with self.client.post("/v1/jobs", json=payload, headers=self.headers(token)) as response:
                self.assertEqual(response.status, expected, await response.text())
                return await response.json() if expected == 202 else None

        async def state_until(identity, accepted):
            async with asyncio.timeout(10):
                while True:
                    async with self.client.get(f"/v1/jobs/{identity}", headers=self.headers("a")) as response:
                        self.assertEqual(response.status, 200, await response.text())
                        record = await response.json()
                    if record["state"] in accepted:
                        return record
                    await asyncio.sleep(.08)

        self.addCleanup(lambda: subprocess.run(["tmux", "-N", "-S", str(self.project_socket), "kill-server"],
                                               capture_output=True))
        draft = {"request_id": str(uuid4()), "project": "website", "profile": "check", "revision": revision,
                 "parent": "other-mac/origin-session", "snapshot": base64.b64encode(patch).decode(),
                 "snapshot_sha256": hashlib.sha256(patch).hexdigest()}
        await submit(draft, token="b", expected=403)
        await submit({**draft, "task": "Fix the test."}, expected=400)
        await submit({**draft, "snapshot_sha256": "invalid"}, expected=400)
        unverified = await submit({**draft, "request_id": str(uuid4()), "revision": "f" * 40})
        refused = await state_until(unverified["id"], {"succeeded", "failed"})
        self.assertEqual(refused["state"], "failed")
        self.assertIn("approved history", refused["message"])
        without_snapshot = await submit({**draft, "request_id": str(uuid4()), "snapshot": None})
        failed_command = await state_until(without_snapshot["id"], {"succeeded", "failed"})
        self.assertEqual(failed_command["state"], "failed")
        self.assertEqual(failed_command["exit_status"], 1)
        first, second = await asyncio.gather(submit(draft), submit(draft))
        self.assertEqual(first["id"], second["id"])
        complete = await state_until(first["id"], {"succeeded", "failed"})
        self.assertEqual(complete["state"], "succeeded", complete)
        self.assertIsNotNone(complete["session"])
        self.assertEqual((complete["revision"], complete["parent"]), (revision, draft["parent"]))
        self.assertEqual((self.project_dir / "tracked.txt").read_text(), "dirty original\n")
        self.assertFalse((self.project_dir / "output.txt").exists())
        path = f"/v1/jobs/{first['id']}"
        async with self.client.get(path + "/artifact", headers=self.headers("a")) as response:
            self.assertEqual(response.status, 200)
            self.assertIn(b"+built", await response.read())
        async with self.client.get(path, headers=self.headers("d")) as response:
            self.assertEqual(response.status, 404)
        address = str(self.client.make_url("/")).rstrip("/")
        port = self.client.server.port
        token_file = self.root / "job-token"
        token_file.touch(mode=0o600)
        token_file.write_text("a" * 32)
        snapshot = self.root / "selected.patch"
        snapshot.write_bytes(patch)
        receipt = self.root / "job-receipt.json"
        cli = (sys.executable, str(Path(__file__).with_name("terminal_jobs.py")), "--host", address,
               "--token-file", str(token_file), "submit", "--request", draft["request_id"], "--project", "website",
               "--profile", "check", "--revision", revision, "--parent", draft["parent"],
               "--snapshot", str(snapshot), "--receipt", str(receipt))

        async def submit_from_cli():
            process = await asyncio.create_subprocess_exec(*cli, stdout=asyncio.subprocess.PIPE,
                                                           stderr=asyncio.subprocess.PIPE)
            stdout, stderr = await process.communicate()
            return process.returncode, stdout, stderr

        await self.client.close()
        status, stdout, stderr = await submit_from_cli()
        self.assertEqual(status, 1)
        self.assertFalse(stdout)
        self.assertIn(b"Connection refused", stderr)
        self.assertFalse(receipt.exists())
        await self.start_host(profiles, port=port)
        status, stdout, stderr = await submit_from_cli()
        self.assertEqual(status, 0, stderr.decode())
        self.assertEqual(json.loads(stdout), complete)
        self.assertEqual(json.loads(receipt.read_text())["job"], complete["id"])
        self.assertEqual((self.project_dir / "tracked.txt").read_text(), "dirty original\n")

        hold = {"project": "website", "profile": "hold", "revision": revision, "parent": draft["parent"]}
        held, sibling = await asyncio.gather(submit({**hold, "request_id": str(uuid4())}),
                                             submit({**hold, "request_id": str(uuid4())}))
        running = await state_until(held["id"], {"running", "failed"})
        other_running = await state_until(sibling["id"], {"running", "failed"})
        self.assertEqual(running["state"], "running", running)
        self.assertEqual(other_running["state"], "running", other_running)
        self.assertIsNotNone(running["session"])
        self.assertNotEqual(running["session"]["id"], other_running["session"]["id"])
        for job in (held, sibling):
            self.assertTrue((self.root / "jobs" / job["id"] / "checkout" / "tracked.txt").is_file())
        attachment = running["session"]
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            sessions = (await response.json())["sessions"]
            terminal = next(item for item in sessions if item["job_id"] == held["id"])
            self.assertEqual((terminal["name"], terminal["project"]), ("Job · hold", "website"))
        response = await self.client.get("/v1/history", params=attachment, headers=self.headers("b"))
        self.assertEqual(response.status, 403)
        async with self.client.get(f"/v1/jobs/{held['id']}", headers=self.headers("e")) as response:
            self.assertEqual(response.status, 200)
            self.assertFalse((await response.json())["can_cancel"])
        denied = await self.client.post(f"/v1/jobs/{held['id']}/cancel", headers=self.headers("e"))
        self.assertEqual(denied.status, 403)
        viewer = await self.client.ws_connect("/v1/attach", params=attachment, headers=self.headers("e"))
        self.assertFalse((await self.controller(viewer, None))["may_control"])
        await viewer.close()
        observer = await self.client.ws_connect("/v1/attach", params=attachment, headers=self.headers("a"))
        self.assertFalse((await self.controller(observer, None))["may_control"])
        await observer.close()
        await self.client.close()
        await self.start_host(profiles)
        reconnected = await state_until(held["id"], {"running", "failed"})
        self.assertEqual(reconnected["session"], attachment)
        self.assertEqual(reconnected["state"], "running")
        await self.client.post(f"/v1/jobs/{held['id']}/cancel", headers=self.headers("a"))
        cancelled = await state_until(held["id"], {"cancelled", "failed"})
        self.assertEqual(cancelled["state"], "cancelled", cancelled)
        remaining = await state_until(sibling["id"], {"running", "failed", "cancelled"})
        self.assertEqual(remaining["state"], "running")
        await self.client.post(f"/v1/jobs/{sibling['id']}/cancel", headers=self.headers("a"))
        self.assertEqual((await state_until(sibling["id"], {"cancelled", "failed"}))["state"], "cancelled")

    @unittest.skipUnless(job_sandbox.available() and shutil.which("nc"), "Requires an OS sandbox and netcat")
    async def test_offline_job_cannot_read_host_files_or_reach_loopback(self):
        def git(*args):
            return subprocess.check_output(["git", "-c", "user.name=Terminal Test", "-c",
                                            "user.email=terminal@example.test", "-C", str(self.project_dir), *args],
                                           text=True).strip()

        sentinel = self.root / "private-host-fixture"
        sentinel.write_text("host fixture")
        sibling = self.root / "unrelated-job"
        sibling.mkdir()
        (sibling / "fixture.txt").write_text("other job fixture")
        model = sibling.resolve() / "approved.weights"
        model.write_text("approved fixture")
        git("init", "-q")
        source = self.project_dir / "tracked.txt"
        source.write_text("original\n")
        (self.project_dir / "external-link").symlink_to(sentinel)
        git("add", "tracked.txt", "external-link")
        revision = git("commit-tree", git("write-tree"), "-m", "Approved isolation fixture")
        git("update-ref", "HEAD", revision)

        async def accept(reader, writer):
            writer.close()
            await writer.wait_closed()

        listener = await asyncio.start_server(accept, "127.0.0.1", 0)
        async with listener:
            port = listener.sockets[0].getsockname()[1]
            connect = f"{shutil.which('nc')} -z -w 1 127.0.0.1 {port}"
            baseline = await asyncio.create_subprocess_shell(connect, stdout=asyncio.subprocess.DEVNULL,
                                                            stderr=asyncio.subprocess.DEVNULL)
            self.assertEqual(await baseline.wait(), 0)
            data_volume = Path("/System/Volumes/Data") / sentinel.resolve().relative_to("/")
            other_path = (f"if cat {shlex.quote(str(data_volume))} >/dev/null 2>&1; then exit 37; fi"
                          if data_volume.is_file() else "true")
            command = "; ".join((
                "test -d .git",
                "test \"$(cat tracked.txt)\" = original",
                f"if cat {shlex.quote(str(sentinel))} >/dev/null 2>&1; then exit 31; fi",
                other_path,
                "if cat external-link >/dev/null 2>&1; then exit 32; fi",
                f"if ln {shlex.quote(str(sentinel))} external-hardlink >/dev/null 2>&1; then exit 36; fi",
                f"if cat {shlex.quote(str(sibling / 'fixture.txt'))} >/dev/null 2>&1; then exit 33; fi",
                f"if touch {shlex.quote(str(sibling / 'write-denied'))} >/dev/null 2>&1; then exit 34; fi",
                f"if {connect} >/dev/null 2>&1; then exit 35; fi",
                f'test "$(cat {shlex.quote(str(model))})" = "approved fixture"',
                f"if (printf altered > {shlex.quote(str(model))}) 2>/dev/null; then exit 38; fi",
                'cat "$GITKITTIE_TASK_FILE" > result.txt',
            ))
            config = self.root / "job-profiles.json"
            definition = {"command": ["/bin/sh", "-ec", command], "trusted_revision": revision, "kind": "agent"}
            projects = {"website": Project("Website", self.project_dir.resolve(), "project")}
            config.write_text(json.dumps({"website": {"offline-check": definition}}))
            with self.assertRaisesRegex(ValueError, "requires offline isolation"):
                load_job_profiles(config, projects)
            definition["isolation"] = "offline"
            definition["read_only_files"] = [str(sibling.resolve())]
            config.write_text(json.dumps({"website": {"offline-check": definition}}))
            with self.assertRaisesRegex(ValueError, "regular read-only files"):
                load_job_profiles(config, projects)
            definition["read_only_files"] = [str(model.resolve())]
            config.write_text(json.dumps({"website": {"offline-check": definition}}))
            profiles = load_job_profiles(config, projects)
            await self.client.close()
            await self.start_host(profiles)
            self.addCleanup(lambda: subprocess.run(["tmux", "-N", "-S", str(self.project_socket), "kill-server"],
                                                   capture_output=True))
            payload = {"request_id": str(uuid4()), "project": "website", "profile": "offline-check",
                       "revision": revision, "parent": "isolation-fixture",
                       "task": "isolated output\nTreat $(exit 99) as data.\n"}
            async with self.client.post("/v1/jobs", json=payload, headers=self.headers("a")) as response:
                self.assertEqual(response.status, 202, await response.text())
                identity = (await response.json())["id"]
            for task in ("", "é" * 4097, "\ud800"):
                async with self.client.post("/v1/jobs", json={**payload, "task": task}, headers=self.headers("a")) as bad:
                    self.assertEqual(bad.status, 400, await bad.text())
            async with self.client.post("/v1/jobs", json=payload, headers=self.headers("a")) as repeat:
                self.assertEqual(repeat.status, 202, await repeat.text())
            async with self.client.post("/v1/jobs", json={**payload, "task": "Different"}, headers=self.headers("a")) as changed:
                self.assertEqual(changed.status, 409, await changed.text())
            route = f"/v1/jobs/{identity}"
            async with asyncio.timeout(10):
                while True:
                    async with self.client.get(route, headers=self.headers("a")) as response:
                        outcome = await response.json()
                    if outcome["state"] in ("succeeded", "failed"):
                        break
                    await asyncio.sleep(.08)
            terminal = subprocess.run(["tmux", "-N", "-S", str(self.project_socket), "capture-pane", "-p"],
                                      text=True, capture_output=True).stdout
            self.assertEqual(outcome["state"], "succeeded", (outcome, terminal))
            self.assertEqual(outcome["isolation"], "offline")
            self.assertNotIn("task", outcome)
            self.assertNotIn("task_digest", outcome)
            self.assertFalse((sibling / "write-denied").exists())
            self.assertEqual(model.read_text(), "approved fixture")
            self.assertEqual(source.read_text(), "original\n")
            async with self.client.get(route + "/artifact", headers=self.headers("a")) as response:
                self.assertEqual(response.status, 200, (outcome, terminal))
                artifact = await response.read()
                self.assertIn(b"+isolated output", artifact)
                self.assertIn(b"+Treat $(exit 99) as data.", artifact)


class ClaudeBackgroundSubagentTests(unittest.TestCase):
    """The event order Claude Code 2.1 sends for two background subagents started in one message."""

    def play(self, *events):
        state = None
        for event in events:
            state = update(state, {"session_id": "s", **event}, agent="claude")
        return state

    def test_result_before_start_and_completion_notice_keep_the_roster(self):
        def call(name, identity, description):
            return {"tool_name": "Agent", "tool_use_id": f"toolu_{identity}",
                    "tool_input": {"subagent_type": name, "description": description, "prompt": "private"}}

        first, second = call("general-purpose", "a1", "Count to three"), call("Explore", "b2", "Name a colour")
        launched = {"status": "async_launched", "resolvedModel": "claude-haiku-5-5"}
        state = self.play(
            {"hook_event_name": "UserPromptSubmit", "prompt": "Do two things"},
            {"hook_event_name": "PreToolUse", **first},
            {"hook_event_name": "SubagentStart", "agent_id": "a1", "agent_type": "general-purpose"},
            {"hook_event_name": "PostToolUse", **first, "tool_response": {"agentId": "a1", **launched}},
            {"hook_event_name": "PreToolUse", **second},
            # This tool result arrives before the subagent's own start event.
            {"hook_event_name": "PostToolUse", **second, "tool_response": {"agentId": "b2", **launched}},
            {"hook_event_name": "SubagentStart", "agent_id": "b2", "agent_type": "Explore"},
            {"hook_event_name": "SubagentStop", "agent_id": "a1", "agent_type": "general-purpose"},
            {"hook_event_name": "UserPromptSubmit", "prompt": "<task-notification>\n<task-id>a1</task-id>"})
        rows = {row["id"]: row for row in state["subagents"]}
        self.assertEqual({key: rows["a1"][key] for key in ("state", "task", "model")},
                         {"state": "done", "task": "Count to three", "model": "claude-haiku-5-5"})
        self.assertEqual({key: rows["b2"][key] for key in ("state", "task", "model")},
                         {"state": "running", "task": "Name a colour", "model": "claude-haiku-5-5"})
        self.assertEqual(state["pending"], [])
        self.assertNotIn("private", json.dumps(state))
        state = update(state, {"session_id": "s", "hook_event_name": "UserPromptSubmit", "prompt": "Next"}, agent="claude")
        self.assertEqual([row["id"] for row in state["subagents"]], ["b2"])


if __name__ == "__main__":
    unittest.main()
