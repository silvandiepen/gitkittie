import json
import os
import shutil
import sqlite3
import subprocess
import types
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

import conversations
import focus
import new_sessions
from terminal_host import Tmux

FIXTURES = Path(__file__).with_name("fixtures") / "focus"
CODEX_THREAD = "01a22666-7adb-71a1-9089-e76ce725bc58"


def epoch(text):
    return focus.stamp(text)


class SanitizeTests(unittest.TestCase):
    def test_one_printable_line_of_at_most_eighty_characters(self):
        self.assertEqual(focus.sanitize("  Fixing\tthe\n picker \x1b[31m now\x07 "), "Fixing the picker [31m now")
        self.assertIsNone(focus.sanitize(" \n\t "))
        self.assertIsNone(focus.sanitize(None))
        self.assertIsNone(focus.sanitize(12))
        long = focus.sanitize("word " * 40)
        self.assertEqual(len(long), focus.MAX_LENGTH)
        self.assertTrue(long.endswith("…"))
        self.assertEqual(focus.sanitize("x" * 80), "x" * 80)

    def test_a_prompt_keeps_its_first_non_empty_line(self):
        self.assertEqual(focus.first_line("\n\n  Do the thing  \nsecond"), "Do the thing")
        self.assertIsNone(focus.first_line("\n \n"))

    def test_the_pane_report_is_validated(self):
        good = json.dumps({"text": " Fixing it ", "at": 1764579600.5})
        self.assertEqual(focus.parse_report(good), ("Fixing it", 1764579600.5))
        for bad in ("", "text", "[]", "{}", '{"text": "x"}', '{"text": "x", "at": "now"}', '{"text": "x", "at": true}',
                    '{"text": "", "at": 1}', '{"text": "x", "at": -1}', "{" + " " * 2000 + "}", None):
            self.assertIsNone(focus.parse_report(bad), bad)


class TranscriptTests(unittest.TestCase):
    def setUp(self):
        self.reader = focus.TranscriptFocus()
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)

    def read(self, name, agent):
        return self.reader.read(str(FIXTURES / name), agent)

    def test_claude_reads_the_in_progress_step_of_the_latest_todo_write(self):
        found = self.read("claude_plan.jsonl", "claude")
        self.assertEqual(found["plan"], ("Fixing the folder picker", epoch("2026-12-01T09:05:00.000Z")))
        self.assertEqual(found["prompt"], ("Fix the sidebar folder picker.", epoch("2026-12-01T09:00:00.000Z")))

    def test_claude_without_a_plan_has_only_the_prompt(self):
        found = self.read("claude_prompt.jsonl", "claude")
        self.assertIsNone(found["plan"])
        text, at = found["prompt"]
        # The tool result, the skill text (isMeta) and the task notification are not prompts.
        self.assertTrue(text.startswith("Add a dark mode toggle to the settings page"))
        self.assertEqual(len(text), focus.MAX_LENGTH)
        self.assertEqual(at, epoch("2026-12-01T10:00:00.000Z"))

    def test_claude_plan_with_nothing_in_progress_gives_no_plan(self):
        found = self.read("claude_plan_done.jsonl", "claude")
        self.assertIsNone(found["plan"])
        self.assertEqual(found["prompt"][0], "Tidy the readme")

    def test_codex_reads_update_plan_and_skips_its_injected_context(self):
        found = self.read("codex_plan.jsonl", "codex")
        self.assertEqual(found["plan"], ("Port it to the new store", epoch("2026-12-01T09:00:20.000Z")))
        self.assertEqual(found["prompt"], ("Port the history view to the new store.", epoch("2026-12-01T09:00:02.000Z")))

    def test_codex_without_a_plan_has_the_prompt(self):
        found = self.read("codex_prompt.jsonl", "codex")
        self.assertIsNone(found["plan"])
        self.assertEqual(found["prompt"][0], "Why does the login test flake on CI?")

    def test_other_agents_and_missing_files_have_nothing(self):
        self.assertIsNone(self.reader.read(str(FIXTURES / "claude_plan.jsonl"), "gemini"))
        self.assertIsNone(self.reader.read(str(FIXTURES / "missing.jsonl"), "claude"))

    def copy(self, name):
        target = Path(self.folder.name) / "t.jsonl"
        shutil.copy(FIXTURES / name, target)
        return target

    def append(self, path, name, count=1):
        lines = (FIXTURES / name).read_text().splitlines(keepends=True)
        with open(path, "a") as handle:
            handle.writelines(lines[-count:])

    def test_a_growing_file_reads_only_its_new_lines(self):
        path = self.copy("claude_prompt.jsonl")
        self.assertIsNone(self.reader.read(str(path), "claude")["plan"])
        with mock.patch.object(conversations, "lines_backward", wraps=conversations.lines_backward) as backward:
            self.append(path, "claude_plan.jsonl", 3)
            found = self.reader.read(str(path), "claude")
            self.assertEqual(backward.call_count, 0)
        self.assertEqual(found["plan"][0], "Fixing the folder picker")
        # The prompt of the fixture it came from is older than the plan lines it grew by.
        self.assertTrue(found["prompt"][0].startswith("Add a dark mode toggle"))
        with mock.patch.object(conversations, "lines_forward", wraps=conversations.lines_forward) as forward:
            self.assertEqual(self.reader.read(str(path), "claude")["plan"][0], "Fixing the folder picker")
            self.assertEqual(forward.call_count, 0)

    def test_a_half_written_last_line_waits_for_its_end(self):
        path = self.copy("claude_prompt.jsonl")
        self.reader.read(str(path), "claude")
        last = (FIXTURES / "claude_plan.jsonl").read_text().splitlines()[3]
        with open(path, "a") as handle:
            handle.write(last[:40])
        self.assertIsNone(self.reader.read(str(path), "claude")["plan"])
        with open(path, "a") as handle:
            handle.write(last[40:] + "\n")
        self.assertEqual(self.reader.read(str(path), "claude")["plan"][0], "Fixing the folder picker")

    def test_a_replaced_or_shortened_file_is_read_again(self):
        path = self.copy("claude_plan.jsonl")
        self.assertEqual(self.reader.read(str(path), "claude")["plan"][0], "Fixing the folder picker")
        shutil.copy(FIXTURES / "claude_prompt.jsonl", path)
        found = self.reader.read(str(path), "claude")
        self.assertIsNone(found["plan"])
        self.assertTrue(found["prompt"][0].startswith("Add a dark mode toggle"))

    def test_a_later_plan_without_an_in_progress_step_clears_the_plan(self):
        path = self.copy("claude_plan.jsonl")
        self.reader.read(str(path), "claude")
        self.append(path, "claude_plan_done.jsonl", 1)
        self.assertIsNone(self.reader.read(str(path), "claude")["plan"])

    def test_the_cache_is_bounded(self):
        for index in range(focus.MAX_FILES + 5):
            path = Path(self.folder.name) / f"{index}.jsonl"
            shutil.copy(FIXTURES / "claude_prompt.jsonl", path)
            self.reader.read(str(path), "claude")
        self.assertLessEqual(len(self.reader.files), focus.MAX_FILES)


class ResolveTests(unittest.TestCase):
    PLAN = ("Fixing the picker", 200.0)
    PROMPT = ("Fix the picker", 100.0)

    def test_the_agents_own_line_wins_while_it_is_newer_than_the_prompt(self):
        self.assertEqual(focus.resolve(("Tidying", 150.0), {"plan": self.PLAN, "prompt": self.PROMPT}),
                         ("Tidying", "agent", 150.0))
        self.assertEqual(focus.resolve(("Tidying", 100.0), {"plan": None, "prompt": self.PROMPT}),
                         ("Tidying", "agent", 100.0))

    def test_a_newer_prompt_clears_the_agents_line(self):
        self.assertEqual(focus.resolve(("Tidying", 50.0), {"plan": None, "prompt": self.PROMPT}),
                         ("Fix the picker", "prompt", 100.0))
        self.assertEqual(focus.resolve(("Tidying", 50.0), {"plan": self.PLAN, "prompt": self.PROMPT}),
                         ("Fixing the picker", "plan", 200.0))

    def test_a_plan_beats_a_prompt(self):
        self.assertEqual(focus.resolve(None, {"plan": self.PLAN, "prompt": self.PROMPT}),
                         ("Fixing the picker", "plan", 200.0))

    def test_the_prompt_is_the_fallback_and_nothing_is_nothing(self):
        self.assertEqual(focus.resolve(None, {"plan": None, "prompt": self.PROMPT}), ("Fix the picker", "prompt", 100.0))
        self.assertIsNone(focus.resolve(None, {"plan": None, "prompt": None}))
        self.assertIsNone(focus.resolve(None, None))

    def test_the_agents_line_stands_without_a_transcript(self):
        self.assertEqual(focus.resolve(("Tidying", 5.0), None), ("Tidying", "agent", 5.0))


class WorkingOnTests(unittest.TestCase):
    """From a pane's raw facts to the session fields, with transcripts in a home folder laid out like the agents' own."""

    def setUp(self):
        self.reader = focus.TranscriptFocus()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name).resolve()

    def claude(self, name="claude_plan.jsonl"):
        project = self.home / ".claude" / "projects" / "-Users-x-Repositories-demo"
        project.mkdir(parents=True, exist_ok=True)
        path = project / "8ea2c9c4-043d-4fb7-b028-b0613b33ebda.jsonl"
        shutil.copy(FIXTURES / name, path)
        return json.dumps({"agent": "claude", "state": "running", "transcript": str(path), "timestamp": 1, "subagents": []})

    def codex(self, name="codex_plan.jsonl"):
        day = self.home / ".codex" / "sessions" / "2026" / "12" / "01"
        day.mkdir(parents=True, exist_ok=True)
        shutil.copy(FIXTURES / name, day / f"rollout-2026-12-01T09-00-00-{CODEX_THREAD}.jsonl")

    def test_claude_session_with_a_hook_report_shows_its_plan(self):
        found = self.reader.working_on("claude", self.claude(), None, "", self.home)
        self.assertEqual(found, {"working_on": "Fixing the folder picker", "working_on_source": "plan",
                                 "working_on_at": int(epoch("2026-12-01T09:05:00.000Z"))})

    def test_the_agents_own_line_beats_the_plan_when_newer_than_the_prompt(self):
        mine = json.dumps({"text": "Splitting the picker in two", "at": epoch("2026-12-01T09:06:00.000Z")})
        found = self.reader.working_on("claude", self.claude(), None, mine, self.home)
        self.assertEqual(found["working_on"], "Splitting the picker in two")
        self.assertEqual(found["working_on_source"], "agent")

    def test_a_new_prompt_after_the_agents_line_clears_it(self):
        mine = json.dumps({"text": "Old focus", "at": epoch("2026-12-01T08:00:00.000Z")})
        found = self.reader.working_on("claude", self.claude("claude_prompt.jsonl"), None, mine, self.home)
        self.assertEqual(found["working_on_source"], "prompt")
        self.assertTrue(found["working_on"].startswith("Add a dark mode toggle"))

    def test_codex_is_found_by_its_conversation_id(self):
        self.codex()
        found = self.reader.working_on("codex", "", CODEX_THREAD, "", self.home)
        self.assertEqual((found["working_on"], found["working_on_source"]), ("Port it to the new store", "plan"))
        self.assertEqual(self.reader.working_on("codex", "", "00000000-0000-4000-8000-000000000000", "", self.home), {})

    def test_codex_falls_back_to_its_prompt(self):
        self.codex("codex_prompt.jsonl")
        found = self.reader.working_on("codex", "", CODEX_THREAD, "", self.home)
        self.assertEqual((found["working_on"], found["working_on_source"]),
                         ("Why does the login test flake on CI?", "prompt"))

    def test_codex_is_found_by_the_conversation_its_hook_report_names(self):
        self.codex()
        report = json.dumps({"agent": "codex", "state": "running", "session": CODEX_THREAD, "timestamp": 1})
        found = self.reader.working_on("codex", report, None, "", self.home)
        self.assertEqual((found["working_on"], found["working_on_source"]), ("Port it to the new store", "plan"))

    def test_a_found_transcript_is_remembered_until_it_is_gone(self):
        report = self.claude()
        path = self.reader.transcript("claude", report, None, self.home)
        self.assertIsNotNone(path)
        self.assertEqual(self.reader.transcript("claude", report, None, self.home), path)
        path.unlink()
        self.assertIsNone(self.reader.transcript("claude", report, None, self.home))

    def test_a_pane_without_a_report_or_an_agent_process_has_no_transcript(self):
        self.codex()
        self.assertIsNone(self.reader.transcript("codex", "", None, self.home, str(os.getpid()), "/dev/none", "/work"))
        self.assertIsNone(self.reader.transcript("claude", "", None, self.home, str(os.getpid()), "/dev/none", "/work"))

    def claude_lines(self, records):
        project = self.home / ".claude" / "projects" / "-Users-x-Repositories-demo"
        project.mkdir(parents=True, exist_ok=True)
        path = project / "8ea2c9c4-043d-4fb7-b028-b0613b33ebda.jsonl"
        path.write_text("".join(json.dumps(record) + "\n" for record in records))
        return json.dumps({"agent": "claude", "state": "running", "transcript": str(path), "timestamp": 1, "subagents": []})

    @staticmethod
    def user(text, at, **extra):
        return {"type": "user", "timestamp": at, "message": {"role": "user", "content": text}, **extra}

    def test_summaries_and_harness_notices_are_not_prompts(self):
        report = self.claude_lines([
            self.user("Make the export faster", "2026-12-01T09:00:00.000Z"),
            self.user("This session is being continued from a previous conversation", "2026-12-01T09:01:00.000Z",
                      isCompactSummary=True),
            self.user("<task-notification>\n<task-id>abc</task-id>", "2026-12-01T09:02:00.000Z"),
        ])
        found = self.reader.working_on("claude", report, None, "", self.home)
        self.assertEqual((found["working_on"], found["working_on_source"]), ("Make the export faster", "prompt"))

    def test_a_prompt_buried_under_megabytes_of_output_is_still_found(self):
        noise = {"type": "assistant", "timestamp": "2026-12-01T09:05:00.000Z",
                 "message": {"role": "assistant", "content": [{"type": "text", "text": "x" * 100_000}]}}
        report = self.claude_lines([self.user("Profile the importer", "2026-12-01T09:00:00.000Z"), *[noise] * 30])
        found = self.reader.working_on("claude", report, None, "", self.home)
        self.assertEqual(found["working_on"], "Profile the importer")

    def test_a_transcript_outside_the_accounts_is_not_read(self):
        outside = self.home / "elsewhere.jsonl"
        shutil.copy(FIXTURES / "claude_plan.jsonl", outside)
        report = json.dumps({"agent": "claude", "state": "idle", "transcript": str(outside), "timestamp": 1, "subagents": []})
        self.assertEqual(self.reader.working_on("claude", report, None, "", self.home), {})

    def test_an_agent_without_a_transcript_reports_only_its_own_line(self):
        mine = json.dumps({"text": "Reading logs", "at": 10.0})
        found = self.reader.working_on("gemini", "", None, mine, self.home)
        self.assertEqual(found, {"working_on": "Reading logs", "working_on_source": "agent", "working_on_at": 10})
        self.assertEqual(self.reader.working_on("claude", "", None, "", self.home), {})


class SessionEnvironmentTests(unittest.TestCase):
    def test_a_managed_session_gets_the_command_and_its_folder_on_path(self):
        with tempfile.TemporaryDirectory() as folder:
            db = sqlite3.connect(Path(folder) / "state.sqlite3")
            self.addCleanup(db.close)
            shim = new_sessions.focus_command_for(db, types.SimpleNamespace(executable="tmux"))
            self.assertEqual(shim.resolve(), (Path(folder) / "agent-commands" / focus.SHIM_NAME).resolve())
            holder = types.SimpleNamespace(focus_command=shim)
            words = new_sessions.NewSessions.focus_environment(holder, None)
            self.assertEqual(words[:2], ["-e", f"{focus.ENV_NAME}={shim}"])
            self.assertTrue(words[3].startswith(f"PATH={shim.parent}{os.pathsep}"))
            self.assertEqual(new_sessions.NewSessions.focus_environment(holder, "claude"), [])

    def test_a_database_that_is_not_a_file_installs_nothing(self):
        db = sqlite3.connect(":memory:")
        self.addCleanup(db.close)
        self.assertIsNone(new_sessions.focus_command_for(db, types.SimpleNamespace(executable="tmux")))
        self.assertEqual(new_sessions.NewSessions.focus_environment(types.SimpleNamespace(focus_command=None), None), [])


class CommandTests(unittest.IsolatedAsyncioTestCase):
    """The `gitkittie-focus` command and the inventory, against a real tmux server of its own."""

    def setUp(self):
        if shutil.which("tmux") is None:
            self.skipTest("tmux is needed.")
        folder = tempfile.TemporaryDirectory(prefix="gkt-focus-")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.socket = str(self.root / "tmux")
        self.tmux = ["tmux", "-S", self.socket, "-f", "/dev/null"]
        self.addCleanup(lambda: subprocess.run([*self.tmux, "kill-server"], capture_output=True))

    def run_tmux(self, *args):
        return subprocess.check_output([*self.tmux, *args], text=True).strip()

    def pane(self):
        self.run_tmux("new-session", "-d", "-s", "work", "sleep", "600")
        return self.run_tmux("list-panes", "-t", "work", "-F", "#{pane_id}")

    def command(self, pane, *arguments, tmux=True):
        env = {key: value for key, value in os.environ.items() if key not in ("TMUX", "TMUX_PANE")}
        if tmux:
            env.update(TMUX=f"{self.socket},1,0", TMUX_PANE=pane)
        return subprocess.run([sys.executable, str(Path(focus.__file__)), "--tmux", "tmux", *arguments],
                              env={**env, "TMUX_TMPDIR": str(self.root)}, capture_output=True, text=True)

    def stored(self, pane):
        return self.run_tmux("show-options", "-pqv", "-t", pane, focus.OPTION)

    def test_the_command_stores_a_sanitized_line_on_its_own_pane(self):
        pane = self.pane()
        before = time.time()
        result = self.command(pane, "Fixing", "the\tpicker\n", "\x07now")
        self.assertEqual(result.returncode, 0, result.stderr)
        text, at = focus.parse_report(self.stored(pane))
        self.assertEqual(text, "Fixing the picker now")
        self.assertGreaterEqual(at, before - 1)

    def test_a_long_line_is_cut_and_clear_removes_it(self):
        pane = self.pane()
        self.assertEqual(self.command(pane, "word " * 60).returncode, 0)
        self.assertEqual(len(focus.parse_report(self.stored(pane))[0]), focus.MAX_LENGTH)
        self.assertEqual(self.command(pane, "--clear").returncode, 0)
        self.assertEqual(self.stored(pane), "")

    def test_it_needs_a_line_and_a_tmux_pane(self):
        pane = self.pane()
        self.assertNotEqual(self.command(pane).returncode, 0)
        outside = self.command(pane, "Something", tmux=False)
        self.assertNotEqual(outside.returncode, 0)
        self.assertIn("Agents session", outside.stderr)
        self.assertEqual(self.stored(pane), "")

    def test_the_shim_runs_the_command_and_is_only_rewritten_when_it_changes(self):
        pane = self.pane()
        folder = self.root / "bin"
        shim = focus.install_shim(folder, "tmux")
        self.assertTrue(os.access(shim, os.X_OK))
        first = shim.stat().st_mtime_ns
        self.assertEqual(focus.install_shim(folder, "tmux"), shim)
        self.assertEqual(shim.stat().st_mtime_ns, first)
        env = {**os.environ, "TMUX": f"{self.socket},1,0", "TMUX_PANE": pane}
        result = subprocess.run([str(shim), "Through the shim"], env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(focus.parse_report(self.stored(pane))[0], "Through the shim")

    async def test_the_session_list_shows_the_agents_line(self):
        self.run_tmux("new-session", "-d", "-s", "work", "sleep", "600")
        pane = self.run_tmux("list-panes", "-t", "work", "-F", "#{pane_id}")
        # A legacy report names the agent without hooks; the pane has no transcript, so only the agent's line can show.
        self.run_tmux("set-option", "-p", "-t", pane, "@gitkittie_agent_state", f"{int(time.time())}:running:claude")
        host = Tmux("tmux", {"default": self.socket}, Path("/dev/null"), share_seconds=0)
        (before,) = await host.sessions("default", read_activity=True)
        self.assertIsNone(before.working_on)
        self.assertEqual(self.command(pane, "Wiring the list").returncode, 0)
        (after,) = await host.sessions("default", read_activity=True)
        self.assertEqual((after.working_on, after.working_on_source), ("Wiring the list", "agent"))
        self.assertIsInstance(after.working_on_at, int)
        self.assertEqual(after.payload()["working_on"], "Wiring the list")


if __name__ == "__main__":
    unittest.main()
