"""Subscription usage: Claude Code's recorded limits, the Codex app-server reader, and the status line setup."""

import base64
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

from aiohttp import web

import agent_setup
import agent_usage
import claude_usage
import codex_limits
import usage_history

NOW = 1_800_000_000
HERE = Path(__file__).resolve().parent

# A stand-in for `codex app-server`: it answers the JSON-RPC handshake and one rate-limits read, and behaves as
# the CODEX_HOME folder's `behaviour` file says.
FAKE_CODEX = r'''#!/usr/bin/env python3
import json, os, sys, time
home = os.environ["CODEX_HOME"]
behaviour = open(os.path.join(home, "behaviour")).read().strip() if os.path.exists(os.path.join(home, "behaviour")) else "ok"
open(os.path.join(home, "started"), "a").write("x")
if sys.argv[1:] != ["app-server"]:
    sys.exit(2)
if behaviour == "crash":
    sys.exit(1)
RESULT = {
    "accountId": "acct-secret", "ordinaryUsageAllowed": True,
    "rateLimits": {"limitId": "codex", "limitName": None, "planType": "pro",
                   "primary": {"usedPercent": 40, "windowDurationMins": 300, "resetsAt": %(five)d},
                   "secondary": {"usedPercent": 12, "windowDurationMins": 10080, "resetsAt": %(week)d},
                   "credits": {"hasCredits": True, "unlimited": False, "balance": "5"},
                   "rateLimitReachedType": None},
    "rateLimitsByLimitId": {
        "codex": {"limitId": "codex", "primary": {"usedPercent": 40, "windowDurationMins": 300, "resetsAt": %(five)d}},
        "codex_other": {"limitId": "codex_other", "limitName": "GPT-5.3-Codex-Spark",
                        "primary": {"usedPercent": 3, "windowDurationMins": 300, "resetsAt": %(five)d}}},
    "rateLimitResetCredits": {"availableCount": 2, "credits": None},
}
for line in sys.stdin:
    message = json.loads(line)
    if "id" not in message:
        continue
    if behaviour == "hang":
        time.sleep(60)
    # A notification before the reply must be skipped.
    print(json.dumps({"method": "account/rateLimits/updated", "params": {}}), flush=True)
    if message["method"] == "initialize":
        reply = {"id": message["id"], "result": {"userAgent": "fake"}}
    elif message["method"] == "account/rateLimits/read" and behaviour == "error":
        reply = {"id": message["id"], "error": {"code": -32000, "message": "not signed in as someone@example.com"}}
    elif message["method"] == "account/rateLimits/read":
        reply = {"id": message["id"], "result": RESULT}
    else:
        reply = {"id": message["id"], "error": {"code": -32601, "message": "unknown"}}
    print(json.dumps(reply), flush=True)
''' % {"five": NOW + 2 * 3600, "week": NOW + 3 * 86400}


def claude_payload(five=None, week=None, spend=None, session="s-1"):
    limits = {}
    if five is not None:
        limits["five_hour"] = {"used_percentage": five, "resets_at": NOW + 7200}
    if week is not None:
        limits["seven_day"] = {"used_percentage": week, "resets_at": NOW + 3 * 86400}
    if spend is not None:
        limits["spend_limit"] = spend
    return {"session_id": session, "model": {"display_name": "Opus"}, **({"rate_limits": limits} if limits else {})}


class Scratch(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-usage-")
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name).resolve()
        self.bin = self.home / "bin"
        self.bin.mkdir()

    def claude_account(self, name=".claude-work", plan="Max 5x", signed_in=True, uuid=None, email="someone@example.com"):
        folder = self.home / name
        folder.mkdir(exist_ok=True)
        if signed_in:
            account = {"emailAddress": email, "organizationName": email}
            if plan:
                account["planDisplayName"] = plan
            if uuid:
                account["accountUuid"] = uuid
            # The default folder keeps its account file beside it, in the home folder.
            state = self.home / ".claude.json" if name == ".claude" else folder / ".claude.json"
            state.write_text(json.dumps({"oauthAccount": account}))
        return folder

    def codex_account(self, name=".codex-account1", behaviour=None, signed_in=True, account_id=None, email=None):
        folder = self.home / name
        folder.mkdir(exist_ok=True)
        if signed_in:
            tokens = {"account_id": account_id} if account_id else {}
            if email is not None:
                claims = base64.urlsafe_b64encode(json.dumps({"email": email, "sub": "x"}).encode()).decode().rstrip("=")
                tokens["id_token"] = f"header.{claims}.signature"
            (folder / "auth.json").write_text(json.dumps({"tokens": tokens} if tokens else {}))
        if behaviour:
            (folder / "behaviour").write_text(behaviour)
        return folder

    def fake_codex(self):
        path = self.bin / "codex"
        path.write_text(FAKE_CODEX)
        path.chmod(0o755)
        return path


class StatusLineRecordingTests(Scratch):
    def test_records_both_windows_and_ignores_malformed_ones(self):
        folder = self.claude_account()
        payload = claude_payload(five=23.5, week=41.2)
        payload["rate_limits"]["bogus"] = {"used_percentage": 1, "resets_at": 5}
        self.assertTrue(claude_usage.record(folder, payload, NOW))
        snapshot = claude_usage.read_snapshot(folder)
        self.assertEqual(snapshot["captured_at"], NOW)
        self.assertEqual(set(snapshot["windows"]), {"five_hour", "seven_day"})
        self.assertEqual(snapshot["windows"]["five_hour"]["used_percentage"], 23.5)
        for bad in ({"used_percentage": "50", "resets_at": 10}, {"used_percentage": -1, "resets_at": 10},
                    {"used_percentage": True, "resets_at": 10}, {"used_percentage": 5}, "text"):
            self.assertFalse(claude_usage.record(folder, {"rate_limits": {"five_hour": bad}}, NOW))

    def test_payload_without_limits_writes_nothing(self):
        folder = self.claude_account()
        self.assertFalse(claude_usage.record(folder, claude_payload(), NOW))
        self.assertIsNone(claude_usage.read_snapshot(folder))

    def test_an_older_session_cannot_lower_a_window(self):
        folder = self.claude_account()
        claude_usage.record(folder, claude_payload(five=60), NOW)
        claude_usage.record(folder, claude_payload(five=50, session="s-2"), NOW + 30)
        self.assertEqual(claude_usage.read_snapshot(folder)["windows"]["five_hour"]["used_percentage"], 60)

    def test_a_later_window_replaces_and_a_missing_one_is_kept_until_it_ends(self):
        folder = self.claude_account()
        claude_usage.record(folder, claude_payload(five=60, week=10), NOW)
        later = claude_payload(five=5)
        later["rate_limits"]["five_hour"]["resets_at"] = NOW + 6 * 3600
        claude_usage.record(folder, later, NOW + 3 * 3600)
        windows = claude_usage.read_snapshot(folder)["windows"]
        self.assertEqual(windows["five_hour"]["used_percentage"], 5)
        self.assertEqual(windows["seven_day"]["used_percentage"], 10)
        claude_usage.record(folder, later, NOW + 4 * 86400)
        self.assertNotIn("seven_day", claude_usage.read_snapshot(folder)["windows"])

    def test_spend_limit_keeps_only_declared_fields(self):
        folder = self.claude_account()
        spend = {"used_percentage": 62.8, "resets_at": NOW + 99, "used_usd": 314.12, "limit_usd": 500,
                 "period": "monthly", "email": "x"}
        claude_usage.record(folder, claude_payload(spend=spend), NOW)
        stored = claude_usage.read_snapshot(folder)["windows"]["spend_limit"]
        self.assertEqual(stored["limit_usd"], 500)
        self.assertEqual(stored["period"], "monthly")
        self.assertNotIn("email", stored)

    def test_unreadable_snapshots_are_ignored(self):
        folder = self.claude_account()
        path = claude_usage.state_folder(folder)
        path.mkdir()
        (path / claude_usage.SNAPSHOT_NAME).write_text("{broken")
        self.assertIsNone(claude_usage.read_snapshot(folder))


class StatusLineCommandTests(Scratch):
    def run_command(self, folder, payload, entry=None):
        command = claude_usage.statusline_command(entry or [sys.executable, str(HERE / "claude_usage.py")], folder)
        return subprocess.run(command, shell=True, input=json.dumps(payload), capture_output=True, text=True, timeout=20)

    def test_command_records_and_prints_a_default_line(self):
        folder = self.claude_account()
        result = self.run_command(folder, claude_payload(five=23.5, week=41.2))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "Opus · 5h 24% · 7d 41%")
        self.assertIn("five_hour", claude_usage.read_snapshot(folder)["windows"])
        self.assertEqual(stat.S_IMODE((claude_usage.state_folder(folder) / "usage.json").stat().st_mode), 0o600)

    def test_command_survives_input_that_is_not_json(self):
        folder = self.claude_account()
        result = subprocess.run(claude_usage.statusline_command([sys.executable, str(HERE / "claude_usage.py")], folder),
                                shell=True, input="not json", capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0)
        self.assertIsNone(claude_usage.read_snapshot(folder))

    def test_command_chains_the_original_status_line(self):
        folder = self.claude_account()
        original = self.bin / "original.sh"
        original.write_text('#!/bin/sh\nread input\necho "mine:$input" | cut -c1-40\n')
        original.chmod(0o755)
        agent_setup.write_settings(folder, {"statusLine": {"type": "command", "command": str(original), "padding": 2}}, 0o600)
        agent_setup.install_usage(folder, [sys.executable, str(HERE / "claude_usage.py")])
        command = json.loads((folder / "settings.json").read_text())["statusLine"]
        self.assertEqual(command["padding"], 2)
        result = subprocess.run(command["command"], shell=True, input=json.dumps(claude_payload(five=10)) + "\n",
                                capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(result.stdout.startswith("mine:{"), result.stdout)
        self.assertIn("five_hour", claude_usage.read_snapshot(folder)["windows"])


class StatusLineSetupTests(Scratch):
    entry = ["/py", "/host/claude_usage.py"]

    def settings(self, folder):
        return json.loads((folder / "settings.json").read_text())

    def test_installs_beside_hooks_and_removes_cleanly_when_there_was_none(self):
        folder = self.claude_account()
        agent_setup.write_settings(folder, {"theme": "dark", "hooks": {"Stop": []}}, 0o640)
        self.assertFalse(agent_setup.usage_installed("claude", folder))
        agent_setup.install_usage(folder, self.entry)
        self.assertTrue(agent_setup.usage_installed("claude", folder))
        self.assertIn(str(folder), self.settings(folder)["statusLine"]["command"])
        self.assertEqual(stat.S_IMODE((folder / "settings.json").stat().st_mode), 0o640)
        agent_setup.install_usage(folder, self.entry)  # a second run changes nothing
        agent_setup.remove_usage(folder)
        self.assertEqual(self.settings(folder), {"theme": "dark", "hooks": {"Stop": []}})
        self.assertFalse(agent_setup.usage_installed("claude", folder))

    def test_removal_restores_the_original_status_line(self):
        folder = self.claude_account()
        original = {"type": "command", "command": "~/bin/line.sh", "padding": 1, "refreshInterval": 5}
        agent_setup.write_settings(folder, {"statusLine": original}, 0o600)
        agent_setup.install_usage(folder, self.entry)
        installed = self.settings(folder)["statusLine"]
        self.assertEqual((installed["padding"], installed["refreshInterval"]), (1, 5))
        self.assertEqual(claude_usage.original_status_line(folder), original)
        agent_setup.remove_usage(folder)
        self.assertEqual(self.settings(folder)["statusLine"], original)
        self.assertIsNone(claude_usage.original_status_line(folder))

    def test_refuses_a_status_line_it_cannot_chain(self):
        folder = self.claude_account()
        agent_setup.write_settings(folder, {"statusLine": "echo hi"}, 0o600)
        with self.assertRaises(web.HTTPConflict):
            agent_setup.install_usage(folder, self.entry)
        self.assertEqual(self.settings(folder), {"statusLine": "echo hi"})

    def test_refuses_a_linked_settings_file(self):
        folder = self.claude_account()
        (self.home / "real.json").write_text("{}")
        (folder / "settings.json").symlink_to(self.home / "real.json")
        with self.assertRaises(web.HTTPConflict):
            agent_setup.install_usage(folder, self.entry)

    def test_apply_validates_the_agent_and_runs_the_action(self):
        self.claude_account()
        self.codex_account()
        setup = agent_setup.AgentSetup(self.home / "none")
        for tool in ("claude", "codex"):
            (self.bin / tool).write_text("#!/bin/sh\n")
            (self.bin / tool).chmod(0o755)
        path = f"{self.bin}{os.pathsep}{os.defpath}"
        with patch.object(agent_setup, "usage_entry_point", return_value=self.entry):
            reply = setup.apply("claude", ".claude-work", "usage", path, self.home, "tmux")
        account = [item for agent in reply[0] for item in agent["accounts"] if item["id"] == ".claude-work"][0]
        self.assertTrue(account["usage"])
        with self.assertRaises(web.HTTPBadRequest):
            setup.apply("codex", ".codex-account1", "usage", path, self.home, "tmux")

    def test_entry_point_inside_the_bundle(self):
        with patch.object(sys, "_MEIPASS", "/bundle", create=True):
            self.assertEqual(agent_setup.usage_entry_point(), [sys.executable, "claude-statusline"])
        self.assertEqual(agent_setup.usage_entry_point()[1], str(Path(claude_usage.__file__).resolve()))


class CodexLimitsTests(Scratch):
    def test_reads_the_windows_plan_and_resets_without_account_details(self):
        folder = self.codex_account()
        summary = codex_limits.summarize(codex_limits.read_limits(str(self.fake_codex()), folder, 10))
        self.assertEqual(summary["plan"], "Pro")
        self.assertEqual([(window["label"], window["used_percent"], window["window_minutes"])
                          for window in summary["windows"]],
                         [("5-hour", 40, 300), ("Weekly", 12, 10080), ("GPT-5.3-Codex-Spark 5-hour", 3, 300)])
        self.assertEqual(summary["resets_available"], 2)
        self.assertEqual(summary["credits"], {"unlimited": False, "balance": "5"})
        self.assertNotIn("acct-secret", json.dumps(summary))

    def test_errors_and_crashes_are_reported_without_the_server_message(self):
        executable = str(self.fake_codex())
        for behaviour, text in (("error", "could not read"), ("crash", "stopped")):
            with self.subTest(behaviour):
                folder = self.codex_account(behaviour=behaviour)
                with self.assertRaises(codex_limits.LimitsUnavailable) as caught:
                    codex_limits.read_limits(executable, folder, 10)
                self.assertIn(text, str(caught.exception))
                self.assertNotIn("example.com", str(caught.exception))

    def test_a_hanging_process_times_out_and_is_killed(self):
        folder = self.codex_account(behaviour="hang")
        with self.assertRaises(codex_limits.LimitsUnavailable) as caught:
            codex_limits.read_limits(str(self.fake_codex()), folder, 1)
        self.assertIn("in time", str(caught.exception))

    def test_a_missing_binary(self):
        with self.assertRaises(codex_limits.LimitsUnavailable):
            codex_limits.read_limits(str(self.bin / "absent"), self.codex_account(), 1)

    def test_unexpected_shapes(self):
        with self.assertRaises(codex_limits.LimitsUnavailable):
            codex_limits.summarize({"nothing": 1})
        summary = codex_limits.summarize({"rateLimits": {"primary": {"usedPercent": "x"}, "planType": "unknown"}})
        self.assertEqual((summary["windows"], summary["plan"], summary["resets_available"]), ([], None, None))
        self.assertEqual(codex_limits.duration_label(2880, "x"), "2-day")
        self.assertEqual(codex_limits.duration_label(90, "x"), "90-minute")


class UsageReportTests(Scratch):
    def usage(self, installed=False, cache=60):
        return agent_usage.AgentUsage(lambda folder: installed, timeout=5, cache_seconds=cache)

    def report(self, usage, now=NOW):
        return {entry["title"]: entry for entry in usage.report(f"{self.bin}{os.pathsep}{os.defpath}", self.home, now)}

    def test_claude_account_shows_windows_plan_and_as_of(self):
        folder = self.claude_account()
        claude_usage.record(folder, claude_payload(five=62, week=18), NOW - 600)
        entry = self.report(self.usage(installed=True))["Claude Work"]
        self.assertEqual((entry["state"], entry["plan"], entry["as_of"]), ("ok", "Max 5x", NOW - 600))
        self.assertEqual([(w["label"], w["used_percent"], w["reset"], w["window_minutes"]) for w in entry["windows"]],
                         [("5-hour", 62, False, 300), ("Weekly", 18, False, 10080)])
        self.assertEqual(entry["windows"][0]["resets_at"], NOW + 7200)
        self.assertEqual(entry["email"], "someone@example.com")
        self.assertNotIn("same_login_as", json.dumps(entry).replace('"same_login_as": null', ""))

    def test_an_ended_window_reads_zero_with_its_reset_time(self):
        folder = self.claude_account()
        claude_usage.record(folder, claude_payload(five=90, week=50), NOW)
        entry = self.report(self.usage(installed=True), now=NOW + 8000)["Claude Work"]
        five, week = entry["windows"]
        self.assertEqual((five["used_percent"], five["reset"], five["resets_at"]), (0, True, NOW + 7200))
        self.assertEqual((week["used_percent"], week["reset"]), (50, False))

    def test_claude_states(self):
        self.claude_account(".claude-personal")
        self.claude_account(".claude-out", signed_in=False)
        self.claude_account(".claude")
        installed = self.report(self.usage(installed=True))
        not_installed = self.report(self.usage(installed=False))
        self.assertEqual((installed["Claude Personal"]["state"], installed["Claude Personal"]["action"]), ("no_data", "start_session"))
        self.assertEqual((not_installed["Claude Personal"]["state"], not_installed["Claude Personal"]["action"]), ("not_set_up", "set_up"))
        self.assertNotIn("Claude Out", installed, "an account that is not signed in has no usage to show")
        self.assertIn("Claude", installed)

    def test_spend_limit_is_reported_as_the_agent_gave_it(self):
        folder = self.claude_account()
        spend = {"used_percentage": 62.8, "resets_at": NOW + 99, "used_usd": 314.12, "limit_usd": 500, "period": "monthly"}
        claude_usage.record(folder, claude_payload(five=1, spend=spend), NOW)
        windows = self.report(self.usage(installed=True))["Claude Work"]["windows"]
        self.assertEqual(windows[-1]["label"], "Spend limit")
        self.assertEqual((windows[-1]["used_usd"], windows[-1]["limit_usd"], windows[-1]["period"]), (314.12, 500, "monthly"))

    def test_a_default_account_repeating_a_named_one_is_dropped(self):
        self.fake_codex()
        self.claude_account(".claude", uuid="same")
        self.claude_account(".claude-work", uuid="same")
        self.codex_account(".codex", account_id="acct")
        self.codex_account(".codex-account1", account_id="acct")
        self.assertEqual(sorted(self.report(self.usage())), ["Claude Work", "Codex Account1"])
        self.assertFalse((self.home / ".codex" / "started").exists(), "a repeated account must not be read at all")

    def test_named_accounts_sharing_an_identity_are_both_kept(self):
        self.claude_account(".claude-personal", uuid="same")
        self.claude_account(".claude-work", uuid="same")
        self.assertEqual(sorted(self.report(self.usage())), ["Claude Personal", "Claude Work"])

    def test_each_account_shows_the_address_it_is_signed_in_as(self):
        self.claude_account(".claude-work", uuid="a", email="work@example.com")
        self.claude_account(".claude", uuid="b", email="me@example.com")
        self.claude_account(".claude-odd", uuid="c", email="not an address")
        self.fake_codex()
        self.codex_account(".codex-account1", email="codex@example.com")
        self.codex_account(".codex-account2")
        shown = self.report(self.usage())
        self.assertEqual({title: entry["email"] for title, entry in shown.items()},
                         {"Claude Work": "work@example.com", "Claude": "me@example.com", "Claude Odd": None,
                          "Codex Account1": "codex@example.com", "Codex Account2": None})
        self.assertNotIn("same_login_as", {key for entry in shown.values() for key, value in entry.items() if value})

    def test_a_malformed_codex_token_gives_no_address(self):
        folder = self.codex_account()
        for token in ("nope", "a.b.c", "a." + base64.urlsafe_b64encode(b"[]").decode() + ".c", 5):
            (folder / "auth.json").write_text(json.dumps({"tokens": {"id_token": token}}))
            self.assertIsNone(agent_usage.email("codex", folder, self.home))

    def test_named_accounts_with_one_login_warn_about_each_other_without_sending_the_identity(self):
        self.claude_account(".claude-personal", uuid="same-secret-uuid", email="me@example.com")
        self.claude_account(".claude-work", uuid="same-secret-uuid", email="me@example.com")
        self.claude_account(".claude-other", uuid="different")
        shown = self.report(self.usage())
        self.assertEqual(shown["Claude Personal"]["same_login_as"], "Claude Work")
        self.assertEqual(shown["Claude Work"]["same_login_as"], "Claude Personal")
        self.assertIsNone(shown["Claude Other"]["same_login_as"])
        self.assertNotIn("same-secret-uuid", json.dumps(shown))

    def test_the_same_login_is_only_compared_within_one_agent(self):
        self.fake_codex()
        self.claude_account(".claude-work", uuid="shared")
        self.codex_account(".codex-account1", account_id="shared")
        self.assertEqual({entry["same_login_as"] for entry in self.report(self.usage()).values()}, {None})

    def test_a_default_account_with_its_own_identity_or_none_is_kept(self):
        self.claude_account(".claude", uuid="mine")
        self.claude_account(".claude-work", uuid="other")
        self.fake_codex()
        self.codex_account(".codex")
        self.codex_account(".codex-account1")
        self.assertEqual(sorted(self.report(self.usage())), ["Claude", "Claude Work", "Codex", "Codex Account1"])

    def test_a_default_account_not_signed_in_is_dropped_even_without_a_named_one(self):
        self.claude_account(".claude", signed_in=False)
        self.assertEqual(self.report(self.usage()), {})

    def test_codex_accounts_are_read_cached_and_signed_out_ones_skipped(self):
        executable = self.fake_codex()
        folder = self.codex_account()
        self.codex_account(".codex-account2", signed_in=False)
        usage = self.usage()
        first = self.report(usage)
        self.assertEqual(first["Codex Account1"]["state"], "ok")
        self.assertEqual(first["Codex Account1"]["resets_available"], 2)
        self.assertNotIn("Codex Account2", first)
        self.report(usage)
        self.assertEqual((folder / "started").read_text(), "x", "the second report must come from the cache")
        self.assertFalse((self.home / ".codex-account2" / "started").exists())
        self.assertTrue(executable.exists())

    def test_codex_failures_become_an_unavailable_state(self):
        self.fake_codex()
        self.codex_account(behaviour="error")
        entry = self.report(self.usage())["Codex Account1"]
        self.assertEqual((entry["state"], entry["windows"]), ("unavailable", []))
        self.assertNotIn("example.com", json.dumps(entry))

    def test_without_codex_installed_only_claude_is_listed(self):
        self.codex_account()
        self.claude_account()
        self.assertEqual(list(self.report(self.usage())), ["Claude Work"])

    def test_inventory_hook_up_hides_usage_from_devices_without_control(self):
        import new_sessions
        sessions = new_sessions.NewSessions.__new__(new_sessions.NewSessions)
        sessions.usage = self.usage()
        sessions.home = self.home
        viewer = type("Device", (), {"control": False, "session_destinations": {"a"}})()
        self.assertEqual(sessions.agent_usage(viewer), [])


def steady(start, count, step, used0, per_step):
    return [(start + index * step, used0 + index * per_step) for index in range(count)]


class UsageHistoryTests(Scratch):
    def history(self):
        return usage_history.UsageHistory(self.home / "usage.sqlite3")

    def test_samples_are_kept_per_window_and_pruned_after_a_reset(self):
        history = self.history()
        resets = NOW + 3600
        for at, used in steady(NOW - 1800, 4, 600, 10, 5):
            history.record("claude/.claude", "five_hour", at, used, resets, NOW)
        history.record("claude/.claude", "weekly", NOW, 3, NOW + 86400, NOW)
        self.assertEqual(len(history.samples("claude/.claude", "five_hour", resets)), 4)
        self.assertEqual(len(history.samples("claude/.claude", "weekly", NOW + 86400)), 1)
        # The same reading twice is one sample.
        history.record("claude/.claude", "five_hour", NOW - 1800, 10, resets, NOW)
        self.assertEqual(len(history.samples("claude/.claude", "five_hour", resets)), 4)
        # The window resets: its samples go, the other limit's stay.
        history.record("claude/.claude", "five_hour", NOW + 4000, 1, resets + 18000, NOW + 4000)
        self.assertEqual(history.samples("claude/.claude", "five_hour", resets), [])
        self.assertEqual(len(history.samples("claude/.claude", "five_hour", resets + 18000)), 1)
        self.assertEqual(len(history.samples("claude/.claude", "weekly", NOW + 86400)), 1)
        # A late reading of the window that already ended is ignored.
        history.record("claude/.claude", "five_hour", NOW + 100, 50, resets, NOW + 4000)
        self.assertEqual(history.samples("claude/.claude", "five_hour", resets), [])

    def test_old_windows_of_unused_accounts_are_pruned(self):
        history = self.history()
        history.record("claude/.gone", "weekly", NOW, 3, NOW + 100, NOW)
        history.record("claude/.claude", "weekly", NOW + 3 * 86400, 3, NOW + 4 * 86400, NOW + 3 * 86400)
        self.assertEqual(history.samples("claude/.gone", "weekly", NOW + 100), [])

    def test_history_file_is_private(self):
        self.history()
        self.assertEqual(stat.S_IMODE(os.stat(self.home / "usage.sqlite3").st_mode), 0o600)


class ForecastTests(Scratch):
    RESETS = NOW + 4 * 3600

    def test_steady_pace_gives_an_estimate(self):
        samples = steady(NOW - 1800, 7, 300, 20, 5)  # 5% every 5 minutes, 50% at NOW
        exhausts = usage_history.exhaustion(samples, NOW, self.RESETS)
        self.assertAlmostEqual(exhausts, NOW + 50 * 60, delta=2)

    def test_sparse_readings_give_none(self):
        self.assertIsNone(usage_history.exhaustion(steady(NOW - 1800, 3, 900, 20, 10), NOW, self.RESETS))

    def test_short_span_gives_none(self):
        self.assertIsNone(usage_history.exhaustion(steady(NOW - 600, 5, 120, 20, 2), NOW, self.RESETS))

    def test_stale_readings_give_none(self):
        self.assertIsNone(usage_history.exhaustion(steady(NOW - 5400, 7, 300, 20, 2), NOW, self.RESETS))

    def test_variable_pace_gives_none(self):
        samples = [(NOW - 1800 + index * 300, used) for index, used in enumerate([20, 20, 21, 45, 45, 46, 47])]
        self.assertIsNone(usage_history.exhaustion(samples, NOW, self.RESETS))

    def test_idle_or_falling_gives_none(self):
        self.assertIsNone(usage_history.exhaustion(steady(NOW - 1800, 7, 300, 20, 0), NOW, self.RESETS))
        self.assertIsNone(usage_history.exhaustion(steady(NOW - 1800, 7, 300, 60, -3), NOW, self.RESETS))

    def test_a_window_that_resets_first_gives_none(self):
        samples = steady(NOW - 1800, 7, 300, 20, 1)  # 26% at NOW at 1% per 5 min: 6 hours to go
        self.assertIsNone(usage_history.exhaustion(samples, NOW, NOW + 3600))

    def test_report_forecasts_from_stored_samples_and_takes_the_earliest_window(self):
        folder = self.claude_account()
        usage = agent_usage.AgentUsage(lambda folder: True, history=usage_history.UsageHistory(self.home / "u.sqlite3"))
        for step in range(7):
            at = NOW - 1800 + step * 300
            claude_usage.record(folder, claude_payload(five=20 + step * 5, week=10 + step), at)
            entry = {e["title"]: e for e in usage.report(f"{self.bin}{os.pathsep}{os.defpath}", self.home, at)}["Claude Work"]
        self.assertEqual(entry["forecast"]["window"], "five_hour")
        self.assertEqual(entry["forecast"]["label"], "5-hour")
        self.assertAlmostEqual(entry["forecast"]["exhausts_at"], NOW + 50 * 60, delta=2)

    def test_report_without_enough_samples_has_no_forecast(self):
        folder = self.claude_account()
        usage = agent_usage.AgentUsage(lambda folder: True, history=usage_history.UsageHistory(self.home / "u.sqlite3"))
        claude_usage.record(folder, claude_payload(five=62, week=18), NOW)
        entry = usage.report(f"{self.bin}{os.pathsep}{os.defpath}", self.home, NOW)[0]
        self.assertNotIn("forecast", entry)


def account(title, five, week, agent="claude", group=None, age=60, state="ok", limit_reached=False, now=NOW):
    windows = [{"id": "five_hour", "slot": "five_hour", "label": "5-hour", "used_percent": five, "resets_at": now + 3600,
                "window_minutes": 300, "reset": False, "as_of": now - age},
               {"id": "seven_day", "slot": "weekly", "label": "Weekly", "used_percent": week, "resets_at": now + 86400,
                "window_minutes": 10080, "reset": False, "as_of": now - age}]
    return {"agent": agent, "account": "." + title.lower(), "title": f"{agent.capitalize()} {title}", "state": state,
            "windows": windows, "quota_group": group, "limit_reached": limit_reached}


def winner(entries, excluded=(), agent="claude"):
    agent_usage.recommend(entries, excluded, NOW)
    return [entry["title"] for entry in entries if entry["agent"] == agent and "use_next" in entry]


class RecommendationTests(unittest.TestCase):
    def test_more_room_in_both_windows_wins(self):
        entries = [account("Work", 70, 40), account("Personal", 20, 10)]
        self.assertEqual(winner(entries), ["Claude Personal"])
        self.assertEqual(entries[1]["use_next"]["reason"], "more room in both windows")

    def test_the_tightest_window_decides_not_the_average(self):
        entries = [account("Work", 5, 95), account("Personal", 60, 60)]
        self.assertEqual(winner(entries), ["Claude Personal"])
        self.assertEqual(entries[1]["use_next"]["reason"], "most room left, 40% in the 5-hour window")

    def test_shared_logins_are_one_candidate(self):
        # Two folders of one login are one quota: there is nothing to choose between them.
        entries = [account("Work", 20, 10, group="claude-shared-1"), account("Personal", 20, 10, group="claude-shared-1")]
        self.assertEqual(winner(entries), [])
        entries.append(account("Other", 50, 50))
        self.assertEqual(len(winner(entries)), 1)
        self.assertIn(winner(entries)[0], ("Claude Work", "Claude Personal"))
        entries = [account("Work", 20, 10, group="claude-shared-1"), account("Personal", 20, 10, group="claude-shared-1"),
                   account("Other", 5, 5)]
        self.assertEqual(winner(entries), ["Claude Other"])

    def test_stale_hidden_unavailable_and_reached_accounts_do_not_compete(self):
        entries = [account("Work", 70, 40), account("Personal", 0, 0, age=3 * 3600)]
        self.assertEqual(winner(entries), [])
        entries = [account("Work", 70, 40), account("Personal", 0, 0), account("Spare", 30, 30)]
        self.assertEqual(winner(entries, excluded={"claude/.personal"}), ["Claude Spare"])
        entries = [account("Work", 70, 40), account("Personal", 0, 0, state="signed_out")]
        self.assertEqual(winner(entries), [])
        entries = [account("Work", 70, 40), account("Personal", 0, 0, limit_reached=True)]
        self.assertEqual(winner(entries), ["Claude Work"])

    def test_a_window_that_has_reset_counts_as_full(self):
        entries = [account("Work", 70, 40), account("Personal", 90, 10)]
        entries[1]["windows"][0].update({"reset": True, "used_percent": 0})
        self.assertEqual(winner(entries), ["Claude Personal"])

    def test_agents_are_ranked_separately(self):
        entries = [account("Work", 70, 40), account("Personal", 20, 10), account("One", 80, 80, agent="codex")]
        self.assertEqual(winner(entries, agent="codex"), [])
        self.assertEqual(winner(entries), ["Claude Personal"])

    def test_nothing_left_everywhere_recommends_nothing(self):
        self.assertEqual(winner([account("Work", 100, 100), account("Personal", 100, 90)]), [])


class SlotAndGroupTests(Scratch):
    def test_slots_cover_claude_and_codex_windows(self):
        self.assertEqual(agent_usage.slot_of({"id": "five_hour"}), "five_hour")
        self.assertEqual(agent_usage.slot_of({"id": "seven_day"}), "weekly")
        self.assertEqual(agent_usage.slot_of({"id": "primary", "window_minutes": 300}), "five_hour")
        self.assertEqual(agent_usage.slot_of({"id": "secondary", "window_minutes": 10080}), "weekly")
        self.assertIsNone(agent_usage.slot_of({"id": "spend_limit"}))
        self.assertIsNone(agent_usage.slot_of({"id": "primary", "window_minutes": 60}))

    def test_shared_logins_share_a_quota_group_without_the_identifier(self):
        work, personal = self.claude_account(".claude-work"), self.claude_account(".claude-personal")
        for folder in (work, personal):
            (folder / ".claude.json").write_text(json.dumps({"oauthAccount": {"accountUuid": "uuid-secret", "emailAddress": "me@example.com"}}))
            claude_usage.record(folder, claude_payload(five=10, week=10), NOW)
        report = agent_usage.AgentUsage(lambda folder: True).report(f"{self.bin}{os.pathsep}{os.defpath}", self.home, NOW)
        self.assertEqual({entry["quota_group"] for entry in report}, {"claude-shared-1"})
        self.assertNotIn("uuid-secret", json.dumps(report))


if __name__ == "__main__":
    unittest.main()
