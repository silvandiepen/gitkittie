import os
import sqlite3
import stat
import tempfile
import unittest
from pathlib import Path

import inbox
import inbox_draft
from inbox import GRACE, PRUNE_AFTER, SEPARATOR, Conflict, InboxState, Invalid, WaitSince, item_key, wait_kinds


def session(identity, lineage=None, **fields):
    return {"socket": "test", "id": identity, "generation": "1.2.3", **({"lineage": lineage} if lineage else {}), **fields}


class WaitSinceTests(unittest.TestCase):
    def setUp(self):
        self.now = 1_000_000
        self.db = sqlite3.connect(":memory:")
        self.since = WaitSince(self.db, clock=lambda: self.now)

    def annotate(self, *payloads, complete=True):
        self.since.annotate(list(payloads), complete=complete)
        return payloads[0].get("since")

    def test_kinds_come_from_state_approval_questions_and_limit(self):
        self.assertEqual(wait_kinds(session("$1", agent_state="waiting-for-input", pending_approval={"id": "x"},
                                            pending_questions={"id": "q"}, limit_hit={"window": "weekly"})),
                         ["state:waiting-for-input", "approval", "questions", "limit_hit"])
        self.assertEqual(wait_kinds(session("$1")), [])

    def test_a_wait_keeps_its_start_across_refreshes_and_a_restart(self):
        self.assertEqual(self.annotate(session("$1", agent_state="waiting-for-input")), {"state:waiting-for-input": 1_000_000})
        self.now += 500
        self.assertEqual(self.annotate(session("$1", agent_state="waiting-for-input", pending_approval={"id": "x"})),
                         {"state:waiting-for-input": 1_000_000, "approval": 1_000_500})
        reopened = WaitSince(self.db, clock=lambda: self.now + 9)
        payload = session("$1", agent_state="waiting-for-input")
        reopened.annotate([payload], complete=True)
        self.assertEqual(payload["since"]["state:waiting-for-input"], 1_000_000)

    def test_a_restored_session_keeps_the_start_through_its_lineage(self):
        self.annotate(session("$1", lineage="abc", agent_state="needs-attention"))
        self.now += 60
        again = session("$9", lineage="abc", agent_state="needs-attention")
        self.assertEqual(self.annotate(again), {"state:needs-attention": 1_000_000})

    def test_a_short_gap_continues_the_wait_a_long_one_starts_a_new_wait(self):
        self.annotate(session("$1", agent_state="waiting-for-input"))
        self.now += 30
        self.assertEqual(self.annotate(session("$1")), {"state:waiting-for-input": 1_000_000})
        self.now += 30
        self.assertEqual(self.annotate(session("$1", agent_state="waiting-for-input")), {"state:waiting-for-input": 1_000_000})
        self.now += 10
        self.annotate(session("$1"))
        self.now += GRACE + 1
        self.annotate(session("$1"))
        self.now += 5
        self.assertEqual(self.annotate(session("$1", agent_state="waiting-for-input")), {"state:waiting-for-input": self.now})

    def test_sessions_unseen_for_a_month_are_forgotten_only_after_a_complete_listing(self):
        self.annotate(session("$1", agent_state="done"))
        self.now += PRUNE_AFTER + 1
        self.since.annotate([], complete=False)
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM inbox_since").fetchone()[0], 1)
        self.since.annotate([], complete=True)
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM inbox_since").fetchone()[0], 0)


class InboxStateTests(unittest.TestCase):
    def setUp(self):
        self.now = 2_000_000
        self.state = InboxState(sqlite3.connect(":memory:"), clock=lambda: self.now)
        self.key = item_key("restore:abc", "approval", 1_999_000)

    def entry(self, **fields):
        return {"state": "done", "at": self.now, **fields}

    def test_revisions_and_conflicts(self):
        self.assertEqual(self.state.read(), {"revision": 0, "items": {}})
        saved = self.state.write(0, {self.key: self.entry(by="iPhone")})
        self.assertEqual((saved["revision"], saved["items"][self.key]["by"]), (1, "iPhone"))
        with self.assertRaises(Conflict) as raised:
            self.state.write(0, {})
        self.assertEqual(raised.exception.current["items"][self.key]["state"], "done")
        self.assertEqual(self.state.read()["revision"], 1)
        self.assertEqual(self.state.write(1, {})["revision"], 2)

    def test_later_needs_a_return_time_and_junk_is_refused(self):
        saved = self.state.write(0, {self.key: {"state": "later", "until": self.now + 60, "at": self.now}})
        self.assertEqual(saved["items"][self.key]["until"], self.now + 60)
        for bad in ({self.key: {"state": "later", "at": 1}}, {self.key: {"state": "gone", "at": 1}},
                    {"no-separators": self.entry()}, {self.key: self.entry(at="1")}, {self.key: "done"}, [], None):
            with self.assertRaises(Invalid, msg=bad):
                self.state.write(saved["revision"], bad)
        with self.assertRaises(Invalid):
            self.state.write("1", {})
        with self.assertRaises(Invalid):
            self.state.write(True, {})
        self.assertEqual(self.state.read()["revision"], 1)

    def test_entries_of_sessions_unseen_for_a_month_are_pruned_and_live_ones_kept(self):
        live, gone = item_key("restore:live", "approval", 5), item_key("restore:gone", "approval", 5)
        self.state.write(0, {live: self.entry(), gone: self.entry()})
        self.now += PRUNE_AFTER - 10
        self.assertFalse(self.state.observe([session("$1", lineage="live")]))
        self.now += 20
        self.assertTrue(self.state.observe([session("$1", lineage="live")]))
        self.assertEqual(set(self.state.read()["items"]), {live})
        self.assertEqual(self.state.read()["revision"], 2)

    def test_a_card_for_a_session_that_is_not_listed_ages_out_by_its_own_time(self):
        key = item_key("recover:xyz", "error", 5)
        self.state.write(0, {key: self.entry()})
        self.now += PRUNE_AFTER + 1
        self.assertTrue(self.state.observe([]))
        self.assertEqual(self.state.read()["items"], {})

    def test_a_new_wait_has_a_new_key(self):
        self.assertNotEqual(item_key("restore:a", "approval", 1), item_key("restore:a", "approval", 2))
        self.assertEqual(item_key("restore:a", "approval", 1).count(SEPARATOR), 2)


class DraftPromptTests(unittest.TestCase):
    def test_prompt_keeps_the_last_turns_of_text_and_marks_the_conversation_as_data(self):
        messages = [{"role": "assistant", "kind": "text", "text": f"turn {n}"} for n in range(20)]
        messages.insert(5, {"role": "assistant", "kind": "tool_call", "text": "ls"})
        prompt = inbox_draft.build_prompt(messages)
        self.assertIn("<conversation>", prompt)
        self.assertIn("turn 19", prompt)
        self.assertNotIn("turn 11\n", prompt)
        self.assertEqual(prompt.count("Agent: turn"), inbox_draft.TURNS)
        self.assertNotIn("ls", prompt.split("<conversation>")[1])

    def test_prompt_is_bounded(self):
        huge = [{"role": "user", "kind": "text", "text": "x" * 50_000} for _ in range(8)]
        prompt = inbox_draft.build_prompt(huge)
        self.assertLess(len(prompt), inbox_draft.PROMPT_CHARS + len(inbox_draft.INSTRUCTIONS) + 100)

    def test_context_turns_are_bounded_role_and_text_only(self):
        messages = [{"role": "user" if n % 2 else "assistant", "kind": "text", "text": f"t{n}", "id": "x"} for n in range(20)]
        turns = inbox_draft.context_turns(messages)
        self.assertEqual(len(turns), inbox_draft.TURNS)
        self.assertEqual(turns[-1], {"role": "assistant" if 19 % 2 == 0 else "user", "text": "t19"})
        self.assertEqual(set(turns[0]), {"role", "text"})
        big = inbox_draft.context_turns([{"role": "user", "kind": "text", "text": "x" * 50_000}] * 8)
        self.assertLessEqual(sum(len(turn["text"]) for turn in big), inbox_draft.PROMPT_CHARS + inbox_draft.TURN_CHARS)

    def test_an_empty_conversation_is_refused(self):
        with self.assertRaises(inbox_draft.DraftError):
            inbox_draft.build_prompt([{"role": "assistant", "kind": "tool_call", "text": "ls"}])


class DraftProcessTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.tools = Path(self.scratch.name) / "bin"
        self.tools.mkdir()
        self.config = Path(self.scratch.name) / ".claude-work"
        self.config.mkdir()
        self.record = Path(self.scratch.name) / "record"

    def fake(self, body):
        path = self.tools / "claude"
        path.write_text("#!/bin/sh\n" + body)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)

    def path(self):
        return f"{self.tools}{os.pathsep}/usr/bin{os.pathsep}/bin"

    async def test_runs_the_cli_headless_on_the_sessions_account_with_tools_off(self):
        self.fake(f'echo "$CLAUDE_CONFIG_DIR|$PWD|$*" > {self.record}; cat >> {self.record}; echo "  \\"Yes, go ahead.\\" "\n')
        text = await inbox_draft.draft("PROMPT BODY", self.config, self.path())
        self.assertEqual(text, "Yes, go ahead.")
        written = self.record.read_text()
        self.assertTrue(written.startswith(f"{self.config}|"))
        self.assertIn("-p --model haiku --tools  --no-session-persistence", written)
        self.assertIn("PROMPT BODY", written)
        self.assertNotIn(str(Path.cwd()) + "|", written)

    async def test_a_slow_cli_is_stopped_at_the_timeout_and_its_children_with_it(self):
        pidfile = Path(self.scratch.name) / "pid"
        self.fake(f"sleep 30 &\necho $! > {pidfile}\nwait\n")
        with self.assertRaises(inbox_draft.DraftError) as raised:
            await inbox_draft.draft("p", self.config, self.path(), timeout=0.5)
        self.assertEqual(raised.exception.status, 504)
        child = int(pidfile.read_text())
        for _ in range(40):
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                break
            await __import__("asyncio").sleep(0.05)
        else:
            self.fail("the child kept running")

    async def test_output_over_the_limit_is_refused_and_a_failing_cli_is_an_error(self):
        self.fake("head -c 200000 /dev/zero | tr '\\0' 'a'\n")
        with self.assertRaises(inbox_draft.DraftError):
            await inbox_draft.draft("p", self.config, self.path())
        self.fake("echo nope; exit 3\n")
        with self.assertRaises(inbox_draft.DraftError):
            await inbox_draft.draft("p", self.config, self.path())
        self.fake("echo\n")
        with self.assertRaises(inbox_draft.DraftError):
            await inbox_draft.draft("p", self.config, self.path())

    async def test_a_long_answer_is_cut_and_a_missing_cli_is_unavailable(self):
        self.fake("head -c 5000 /dev/zero | tr '\\0' 'a'\n")
        self.assertEqual(len(await inbox_draft.draft("p", self.config, self.path())), inbox_draft.MAX_DRAFT)
        (self.tools / "claude").unlink()
        with self.assertRaises(inbox_draft.DraftError) as raised:
            await inbox_draft.draft("p", self.config, str(self.tools))
        self.assertEqual(raised.exception.status, 503)


if __name__ == "__main__":
    unittest.main()
