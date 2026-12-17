"""Agent statistics: transcripts are read once and incrementally, counted per day, deduplicated and priced."""

import json
import os
import shutil
import sqlite3
import stat
import tempfile
import time
import unittest
from contextlib import closing
from datetime import datetime
from pathlib import Path
from unittest.mock import patch

import agent_stats

FIXTURES = Path(__file__).resolve().parent / "fixtures"
CLAUDE_SESSION = "11111111-1111-4111-8111-111111111111"
CODEX_SESSION = "22222222-2222-4222-8222-222222222222"
ROLLOUT = f"rollout-2026-12-01T22-00-00-{CODEX_SESSION}.jsonl"


def stamp(text):
    return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()


class StatsCase(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.home = Path(self.directory.name) / "home"
        projects = self.home / ".claude-work" / "projects" / "-Users-x-Repositories-demo"
        projects.mkdir(parents=True)
        self.claude = projects / f"{CLAUDE_SESSION}.jsonl"
        shutil.copy(FIXTURES / "stats_claude_session.jsonl", self.claude)
        self.subagent = projects / CLAUDE_SESSION / "subagents" / "agent-a1.jsonl"
        self.subagent.parent.mkdir(parents=True)
        shutil.copy(FIXTURES / "stats_claude_subagent.jsonl", self.subagent)
        sessions = self.home / ".codex" / "sessions" / "2026" / "12" / "01"
        sessions.mkdir(parents=True)
        self.codex = sessions / ROLLOUT
        shutil.copy(FIXTURES / "stats_codex_rollout.jsonl", self.codex)
        self.stats = agent_stats.AgentStats(Path(self.directory.name) / "stats.sqlite3")
        # Days are local time: pin the zone so the day split does not depend on the machine.
        os.environ["TZ"] = "UTC"
        time.tzset()
        self.addCleanup(lambda: (os.environ.pop("TZ", None), time.tzset()))

    def report(self, days=365, live=()):
        return self.stats.report(self.home, days, live, now=stamp("2026-12-03T00:00:00Z"))

    def sessions(self, report):
        return {(item["agent"], item["id"]): item for item in report["sessions"]}


class ReadingTests(StatsCase):
    def test_claude_response_written_per_content_block_counts_once(self):
        self.assertTrue(self.stats.refresh(self.home))
        session = self.sessions(self.report())[("claude", CLAUDE_SESSION)]
        opus = [row for row in self.report()["days"] if row["model"].startswith("claude-opus-5-5")]
        self.assertEqual(len(opus), 1)
        self.assertEqual((opus[0]["input"], opus[0]["output"], opus[0]["cache_read"], opus[0]["cache_write"],
                          opus[0]["requests"]), (2, 100, 1000, 2000, 1))
        self.assertEqual(session["requests"], 4)
        self.assertEqual(session["account"], ".claude-work")
        self.assertEqual(session["project"], "demo")

    def test_subagent_file_counts_towards_its_parent_session(self):
        self.stats.refresh(self.home)
        session = self.sessions(self.report())[("claude", CLAUDE_SESSION)]
        self.assertIn("claude-haiku-4-5-20251001", session["models"])
        self.assertEqual(session["subagent_tokens"], 300)
        self.assertEqual(session["subagent_requests"], 1)
        self.assertEqual(session["project_path"], "/Users/x/Repositories/demo")

    def test_codex_turns_are_the_difference_between_running_totals(self):
        self.stats.refresh(self.home)
        report = self.report()
        rows = [row for row in report["days"] if row["agent"] == "codex"]
        # The repeated event adds nothing; the day boundary splits the later turns.
        self.assertEqual([(row["date"], row["input"], row["cache_read"], row["output"]) for row in rows],
                         [("2026-12-01", 1600, 1400, 300), ("2026-12-02", 1000, 1000, 300)])
        self.assertEqual({row["model"] for row in rows}, {"gpt-6-astra"})
        self.assertEqual(self.sessions(report)[("codex", CODEX_SESSION)]["account"], ".codex")

    def test_day_split_uses_the_local_day(self):
        self.stats.refresh(self.home)
        days = {row["date"] for row in self.report()["days"] if row["agent"] == "claude"}
        self.assertEqual(days, {"2026-12-01", "2026-12-02"})
        # Two days back from the 3rd, counting the 3rd, starts on the 2nd.
        recent = self.report(days=2)["days"]
        self.assertEqual({(row["date"], row["agent"]) for row in recent}, {("2026-12-02", "claude"), ("2026-12-02", "codex")})

    def test_a_second_scan_reads_only_what_was_appended(self):
        self.stats.refresh(self.home)
        before = self.report()["sessions"]
        with patch.object(agent_stats, "read_lines", wraps=agent_stats.read_lines) as read:
            self.stats.refresh(self.home)
            self.assertEqual(read.call_count, 0)
        line = json.loads((FIXTURES / "stats_claude_session.jsonl").read_text().splitlines()[1])
        line["message"]["id"], line["timestamp"] = "msg_new", "2026-12-02T10:00:00.000Z"
        with self.claude.open("a") as stream:
            stream.write(json.dumps(line) + "\n")
            # A partial line is left until it is complete.
            stream.write('{"type": "assistant", "mess')
        with patch.object(agent_stats, "read_lines", wraps=agent_stats.read_lines) as read:
            self.stats.refresh(self.home)
            self.assertEqual(read.call_args_list[0].args[1], len((FIXTURES / "stats_claude_session.jsonl").read_bytes()))
        after = self.sessions(self.report())[("claude", CLAUDE_SESSION)]
        self.assertEqual(after["requests"], self.sessions({"sessions": before})[("claude", CLAUDE_SESSION)]["requests"] + 1)
        self.stats.refresh(self.home)
        self.assertEqual(self.sessions(self.report())[("claude", CLAUDE_SESSION)]["requests"], after["requests"])

    def test_a_response_split_across_two_reads_still_counts_once(self):
        self.stats.refresh(self.home)
        requests = self.sessions(self.report())[("claude", CLAUDE_SESSION)]["requests"]
        repeat = json.loads((FIXTURES / "stats_claude_session.jsonl").read_text().splitlines()[1])
        with self.claude.open("a") as stream:
            stream.write(json.dumps(repeat) + "\n")
        self.stats.refresh(self.home)
        self.assertEqual(self.sessions(self.report())[("claude", CLAUDE_SESSION)]["requests"], requests)

    def test_a_file_that_shrank_is_read_again_from_the_start(self):
        self.stats.refresh(self.home)
        lines = self.claude.read_text().splitlines()
        self.claude.write_text(lines[0] + "\n" + lines[3] + "\n")
        self.stats.refresh(self.home)
        session = self.sessions(self.report())[("claude", CLAUDE_SESSION)]
        # The Sonnet turn and the subagent's; the Opus turn is gone with the lines that were cut.
        self.assertEqual(session["requests"], 2)
        self.assertEqual([model for model in session["models"] if model.startswith("claude-opus")], [])
        self.assertEqual(session["output"], 250)

    def test_an_oversized_line_is_skipped_and_the_rest_read(self):
        with self.claude.open("a") as stream:
            stream.write('{"x": "' + "a" * (agent_stats.MAX_LINE + 10) + '"}\n')
            stream.write((FIXTURES / "stats_claude_session.jsonl").read_text().splitlines()[3].replace("msg_b", "msg_after") + "\n")
        self.stats.refresh(self.home)
        self.assertEqual(self.sessions(self.report())[("claude", CLAUDE_SESSION)]["requests"], 5)

    def test_the_work_is_capped_and_continues_on_the_next_refresh(self):
        self.assertFalse(self.stats.refresh(self.home, budget=-1))
        self.assertEqual(self.report()["sessions"], [])
        self.assertTrue(self.stats.refresh(self.home))
        self.assertTrue(self.report()["sessions"])

    def test_the_state_file_is_private_and_holds_no_address(self):
        self.stats.refresh(self.home)
        path = Path(self.stats.path)
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        with closing(sqlite3.connect(path)) as db:
            self.assertNotIn("@", "\n".join(db.iterdump()))


class CostTests(StatsCase):
    def test_cost_follows_the_price_table_with_cache_rates(self):
        tokens = {"input": 1_000_000, "output": 1_000_000, "cache_read": 1_000_000, "cache_write_5m": 1_000_000,
                  "cache_write_1h": 1_000_000, "reasoning": 0}
        self.assertAlmostEqual(agent_stats.cost_of("claude-opus-5-5-20261001", tokens), 4 + 20 + 0.20 + 5 + 8)
        self.assertAlmostEqual(agent_stats.cost_of("claude-sonnet-4-6", tokens), 3 + 15 + 0.30 + 3.75 + 6)

    def test_longest_prefix_wins_and_other_versions_are_not_guessed(self):
        self.assertEqual(agent_stats.price_of("claude-opus-4-1-20250805")[:2], (15, 75))
        self.assertEqual(agent_stats.price_of("claude-opus-4-20250514")[:2], (15, 75))
        self.assertEqual(agent_stats.price_of("claude-opus-4-5")[:2], (5, 25))
        self.assertIsNone(agent_stats.price_of("claude-opus-4-9"))

    def test_an_unknown_model_has_tokens_but_no_cost(self):
        self.stats.refresh(self.home)
        report = self.report()
        unknown = [row for row in report["days"] if row["model"] == "claude-future-9"][0]
        self.assertIsNone(unknown["cost"])
        self.assertEqual(unknown["total_tokens"], 10)
        codex = self.sessions(report)[("codex", CODEX_SESSION)]
        self.assertIsNone(codex["cost"])
        self.assertEqual(codex["unpriced_tokens"], codex["total_tokens"])
        priced = self.sessions(report)[("claude", CLAUDE_SESSION)]
        self.assertGreater(priced["cost"], 0)
        self.assertEqual(priced["unpriced_tokens"], 10)


class LiveTests(StatsCase):
    def test_live_sessions_keep_their_name_after_they_end(self):
        self.stats.refresh(self.home)
        self.stats.remember_live({str(self.claude.resolve()): ("gitkittie-abc", "Fix the build")}, now=1)
        live = self.sessions(self.report(live=[str(self.claude.resolve())]))[("claude", CLAUDE_SESSION)]
        self.assertEqual((live["live"], live["name"], live["tmux_session"]), (True, "Fix the build", "gitkittie-abc"))
        ended = self.sessions(self.report())[("claude", CLAUDE_SESSION)]
        self.assertEqual((ended["live"], ended["name"], ended["tmux_session"]), (False, "Fix the build", None))
        self.assertIsNone(self.sessions(self.report())[("codex", CODEX_SESSION)]["name"])

    def test_the_account_label_is_the_usage_panels_without_an_address(self):
        (self.home / ".claude-work" / ".claude.json").write_text(json.dumps(
            {"oauthAccount": {"emailAddress": "me@example.com", "planDisplayName": "Max 5x"}}))
        self.stats.refresh(self.home)
        report = self.report()
        session = self.sessions(report)[("claude", CLAUDE_SESSION)]
        self.assertEqual((session["account_title"], session["plan"]), ("Claude Work", "Max 5x"))
        self.assertNotIn("@", json.dumps(report))


if __name__ == "__main__":
    unittest.main()
