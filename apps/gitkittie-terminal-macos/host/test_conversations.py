import json
import os
import tempfile
import time
import unittest
from pathlib import Path

import conversations
import report_codex_activity
import terminal_host

THREAD = "0192a1b2-c3d4-4e5f-8a6b-7c8d9e0f1a2b"


def claude_line(role, content, uuid, **extra):
    return json.dumps({"type": role, "uuid": uuid, "timestamp": "2026-01-01T00:00:00Z",
                       "message": {"role": role, "content": content}, **extra})


def codex_line(payload, kind="response_item"):
    return json.dumps({"type": kind, "timestamp": "2026-01-01T00:00:00Z", "payload": payload})


def write_lines(path, lines, trailing=b""):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes("".join(line + "\n" for line in lines).encode() + trailing)


def numbered_claude(count):
    return [claude_line("user" if i % 2 == 0 else "assistant", [{"type": "text", "text": f"message number {i}"}], f"u{i}")
            for i in range(count)]


class ClaudeNormaliseTests(unittest.TestCase):
    def messages(self, *lines):
        return [item for number, line in enumerate(lines) for item in conversations.normalise("claude", line.encode(), number * 1000)]

    def test_blocks_become_one_message_each(self):
        found = self.messages(
            claude_line("user", "plain prompt", "a"),
            claude_line("assistant", [
                {"type": "thinking", "thinking": "pondering"},
                {"type": "text", "text": "answer"},
                {"type": "tool_use", "id": "toolu_1", "name": "Read", "input": {"file_path": "/x/y"}},
            ], "b"),
            claude_line("user", [{"type": "tool_result", "tool_use_id": "toolu_1", "content": [{"type": "text", "text": "file body"}]}], "c"),
        )
        self.assertEqual([(m["role"], m["kind"]) for m in found], [
            ("user", "text"), ("assistant", "thinking"), ("assistant", "text"), ("tool", "tool_call"), ("tool", "tool_result")])
        self.assertEqual([m["id"] for m in found], ["a:0", "b:0", "b:1", "b:2", "c:0"])
        self.assertEqual(found[3]["name"], "Read")
        self.assertEqual(found[3]["text"], '{"file_path":"/x/y"}')
        self.assertEqual(found[3]["call"], found[4]["call"])
        self.assertEqual(found[4]["text"], "file body")
        self.assertEqual(found[0]["time"], "2026-01-01T00:00:00Z")

    def test_unwanted_records_are_skipped(self):
        found = self.messages(
            claude_line("assistant", [{"type": "text", "text": "side"}], "s", isSidechain=True),
            claude_line("user", "meta", "m", isMeta=True),
            claude_line("assistant", [{"type": "thinking", "thinking": ""}], "t"),
            claude_line("user", "<local-command-caveat>Caveat text</local-command-caveat>", "w"),
            claude_line("user", "<command-name>/x</command-name><command-args></command-args>", "w2"),
            json.dumps({"type": "file-history-snapshot", "snapshot": {}}),
            json.dumps({"type": "system", "content": "x"}),
            json.dumps({"type": "attachment"}),
            "not json at all",
            "[1,2]",
        )
        self.assertEqual(found, [])

    def test_background_task_notification_becomes_a_notice(self):
        found = self.messages(claude_line("user", "<task-notification><task-id>1</task-id></task-notification>", "n"))
        self.assertEqual([(m["role"], m["kind"], m["text"]) for m in found], [("notice", "notice", "A background task finished")])

    def test_wrapper_prefix_is_removed_from_a_real_prompt(self):
        found = self.messages(claude_line("user", "<system-reminder>ignore</system-reminder>\nactual question", "p"))
        self.assertEqual(found[0]["text"], "actual question")

    def test_limits_set_truncated(self):
        found = self.messages(
            claude_line("assistant", [{"type": "text", "text": "x" * (conversations.MAX_TEXT + 100)}], "a"),
            claude_line("assistant", [{"type": "tool_use", "id": "t", "name": "Bash", "input": {"command": "y" * 5000}}], "b"),
            claude_line("user", [{"type": "tool_result", "tool_use_id": "t", "content": "z" * 20000}], "c"),
            claude_line("assistant", [{"type": "text", "text": "short"}], "d"),
        )
        self.assertEqual([m.get("truncated") for m in found], [True, True, True, None])
        self.assertEqual(len(found[0]["text"].encode()), conversations.MAX_TEXT)
        self.assertLessEqual(len(found[1]["text"].encode()), conversations.MAX_CALL)
        self.assertLessEqual(len(found[2]["text"].encode()), conversations.MAX_RESULT)

    def test_record_without_uuid_gets_offset_ids(self):
        line = json.dumps({"type": "user", "message": {"content": "hello"}})
        found = conversations.normalise("claude", line.encode(), 1234)
        self.assertEqual(found[0]["id"], "o1234:0")


class CodexNormaliseTests(unittest.TestCase):
    def messages(self, *lines):
        return [item for number, line in enumerate(lines) for item in conversations.normalise("codex", line.encode(), number * 1000)]

    def test_shown_records(self):
        found = self.messages(
            codex_line({"type": "message", "role": "user", "content": [{"type": "input_text", "text": "question"}]}),
            codex_line({"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "reply"}]}),
            codex_line({"type": "function_call", "name": "shell", "arguments": '{"command":["ls"]}', "call_id": "c1"}),
            codex_line({"type": "function_call_output", "call_id": "c1", "output": "a\nb"}),
            codex_line({"type": "custom_tool_call", "name": "apply_patch", "input": "*** Begin", "call_id": "c2"}),
            codex_line({"type": "custom_tool_call_output", "call_id": "c2", "output": "done"}),
            codex_line({"type": "reasoning", "summary": [{"type": "summary_text", "text": "thinking about it"}],
                        "encrypted_content": "SECRET-BLOB"}),
            json.dumps({"type": "compacted", "payload": {}}),
        )
        self.assertEqual([(m["role"], m["kind"]) for m in found], [
            ("user", "text"), ("assistant", "text"), ("tool", "tool_call"), ("tool", "tool_result"),
            ("tool", "tool_call"), ("tool", "tool_result"), ("assistant", "thinking"), ("notice", "notice")])
        self.assertEqual(found[2]["text"], '{"command":["ls"]}')
        self.assertEqual((found[2]["call"], found[3]["call"]), ("c1", "c1"))
        self.assertNotIn("SECRET-BLOB", json.dumps(found))

    def test_skipped_records(self):
        found = self.messages(
            codex_line({"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "rules"}]}),
            codex_line({"type": "message", "role": "user", "content": [
                {"type": "input_text", "text": "<environment_context>\n<cwd>/x</cwd>\n</environment_context>"}]}),
            codex_line({"type": "message", "role": "user", "content": [
                {"type": "input_text", "text": "# AGENTS.md instructions for /x\n\nbe nice"}]}),
            codex_line({"type": "reasoning", "summary": [], "encrypted_content": "blob"}),
            codex_line({"info": {"total": 1}, "type": "token_count"}, kind="event_msg"),
            codex_line({"type": "agent_message", "message": "duplicate"}, kind="event_msg"),
            json.dumps({"type": "session_meta", "payload": {"id": THREAD}}),
        )
        self.assertEqual(found, [])

    def test_agent_message_response_item_is_shown(self):
        found = self.messages(codex_line({"type": "agent_message", "message": "progress note"}))
        self.assertEqual((found[0]["role"], found[0]["text"]), ("assistant", "progress note"))


class PagingTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = Path(self.directory.name) / "c.jsonl"

    def all_backwards(self, limit):
        pages, before = [], None
        while True:
            page = conversations.read_page(self.path, "claude", before=before, limit=limit)
            pages.append(page)
            if not page["more"]:
                return pages
            before = page["start"]

    def test_backward_paging_covers_every_message_once(self):
        write_lines(self.path, numbered_claude(103))
        for limit in (1, 7, 40, 100):
            pages = self.all_backwards(limit)
            texts = [m["text"] for page in reversed(pages) for m in page["messages"]]
            self.assertEqual(texts, [f"message number {i}" for i in range(103)])
            for page in pages:
                self.assertLessEqual(len(page["messages"]), limit)
            ends = [page["end"] for page in pages[1:]]
            self.assertEqual(ends, [page["start"] for page in pages[:-1]])
            self.assertEqual(pages[-1]["start"], 0)

    def test_default_page_is_the_newest_forty_messages_oldest_first(self):
        write_lines(self.path, numbered_claude(100))
        page = conversations.read_page(self.path, "claude")
        self.assertEqual(len(page["messages"]), 40)
        self.assertEqual(page["messages"][0]["text"], "message number 60")
        self.assertEqual(page["messages"][-1]["text"], "message number 99")
        self.assertTrue(page["more"])
        self.assertEqual(page["end"], self.path.stat().st_size)

    def test_limit_is_capped_at_one_hundred(self):
        write_lines(self.path, numbered_claude(150))
        self.assertEqual(len(conversations.read_page(self.path, "claude", limit=10_000)["messages"]), 100)

    def test_after_returns_only_new_complete_lines(self):
        lines = numbered_claude(5)
        write_lines(self.path, lines)
        first = conversations.read_page(self.path, "claude")
        self.assertEqual(conversations.read_page(self.path, "claude", after=first["end"])["messages"], [])
        with open(self.path, "ab") as handle:
            handle.write((claude_line("assistant", [{"type": "text", "text": "fresh"}], "new") + "\n").encode())
        page = conversations.read_page(self.path, "claude", after=first["end"])
        self.assertEqual([m["text"] for m in page["messages"]], ["fresh"])
        self.assertEqual(page["end"], self.path.stat().st_size)
        self.assertEqual(page["start"], first["end"])

    def test_partial_last_line_is_ignored_until_complete(self):
        write_lines(self.path, numbered_claude(3))
        complete = self.path.stat().st_size
        partial = claude_line("assistant", [{"type": "text", "text": "half"}], "p")
        with open(self.path, "ab") as handle:
            handle.write(partial[:30].encode())
        page = conversations.read_page(self.path, "claude")
        self.assertEqual(page["end"], complete)
        self.assertEqual(len(page["messages"]), 3)
        forward = conversations.read_page(self.path, "claude", after=complete)
        self.assertEqual((forward["messages"], forward["end"]), ([], complete))
        with open(self.path, "ab") as handle:
            handle.write((partial[30:] + "\n").encode())
        forward = conversations.read_page(self.path, "claude", after=complete)
        self.assertEqual([m["text"] for m in forward["messages"]], ["half"])

    def test_oversized_line_becomes_a_notice_without_being_parsed(self):
        huge = claude_line("assistant", [{"type": "text", "text": "q" * (conversations.MAX_LINE + 10)}], "big")
        lines = numbered_claude(2) + [huge] + numbered_claude(2)
        write_lines(self.path, lines)
        pages = self.all_backwards(40)
        # The big record uses up the scan budget, so the page ends right after it.
        self.assertEqual(len(pages), 2)
        page = [m for p in reversed(pages) for m in p["messages"]]
        self.assertEqual([(m["kind"], m["text"]) for m in page][2], ("notice", conversations.LARGE_RECORD))
        self.assertEqual(len(page), 5)
        self.assertNotIn("qqqq", json.dumps(page))
        forward, offset = [], 0
        while offset < self.path.stat().st_size:
            step = conversations.read_page(self.path, "claude", after=offset)
            forward += step["messages"]
            offset = step["end"]
        self.assertEqual(forward, page)

    def test_oversized_first_line_is_found_when_paging_to_the_start(self):
        huge = claude_line("assistant", [{"type": "text", "text": "q" * (conversations.MAX_LINE + 10)}], "big")
        write_lines(self.path, [huge] + numbered_claude(3))
        pages = self.all_backwards(2)
        self.assertEqual(pages[-1]["start"], 0)
        self.assertEqual(pages[-1]["messages"][0]["text"], conversations.LARGE_RECORD)

    def test_offset_must_be_a_line_start(self):
        write_lines(self.path, numbered_claude(3))
        with self.assertRaises(conversations.BadOffset):
            conversations.read_page(self.path, "claude", before=5)
        with self.assertRaises(conversations.BadOffset):
            conversations.read_page(self.path, "claude", after=10 ** 9)
        with self.assertRaises(conversations.BadOffset):
            conversations.read_page(self.path, "claude", before=0, after=0)

    def test_empty_and_missing_trailing_newline(self):
        self.path.write_bytes(b"")
        page = conversations.read_page(self.path, "claude")
        self.assertEqual((page["messages"], page["start"], page["end"], page["more"]), ([], 0, 0, False))
        self.path.write_bytes(numbered_claude(1)[0].encode())
        self.assertEqual(conversations.read_page(self.path, "claude")["messages"], [])

    def test_a_sixty_megabyte_file_pages_without_reading_it_all(self):
        filler = claude_line("assistant", [{"type": "text", "text": "w" * 900}], "f")
        with open(self.path, "wb") as handle:
            line = (filler + "\n").encode()
            for _ in range(60 * 1024 * 1024 // len(line)):
                handle.write(line)
            handle.write((numbered_claude(1)[0] + "\n").encode())
        self.assertGreater(self.path.stat().st_size, 59 * 1024 * 1024)
        stats = {}
        started = time.perf_counter()
        page = conversations.read_page(self.path, "claude", stats=stats)
        self.assertLess(time.perf_counter() - started, 1.0)
        self.assertEqual(len(page["messages"]), 40)
        self.assertLess(stats["bytes_read"], 2 * 1024 * 1024)
        stats = {}
        older = conversations.read_page(self.path, "claude", before=page["start"], stats=stats)
        self.assertLess(stats["bytes_read"], 2 * 1024 * 1024)
        self.assertEqual(older["end"], page["start"])

    def test_scan_limit_stops_a_page_of_large_records(self):
        big = [claude_line("assistant", [{"type": "text", "text": "b" * 100_000}], f"b{i}") for i in range(20)]
        write_lines(self.path, big)
        stats = {}
        page = conversations.read_page(self.path, "claude", stats=stats)
        self.assertLess(len(page["messages"]), 20)
        self.assertTrue(page["more"])
        self.assertLess(stats["bytes_read"], 1024 * 1024)

    def test_codex_pages(self):
        write_lines(self.path, [
            codex_line({"type": "message", "role": "user", "id": f"m{i}", "content": [{"type": "input_text", "text": f"q{i}"}]})
            for i in range(10)])
        first = conversations.read_page(self.path, "codex", limit=4)
        second = conversations.read_page(self.path, "codex", before=first["start"], limit=4)
        self.assertEqual([m["text"] for m in second["messages"] + first["messages"]], [f"q{i}" for i in range(2, 10)])
        self.assertEqual(first["messages"][0]["id"], "m6:0")


    def test_codex_page_recovers_messages_behind_large_tool_results(self):
        prompt = codex_line({"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Earlier question"}]})
        chat = codex_line({"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Latest answer"}]})
        tool = codex_line({"type": "function_call_output", "output": "x" * (conversations.MAX_SCAN + 1)})
        write_lines(self.path, [prompt, tool, tool, chat])
        page = conversations.read_page(self.path, "codex", limit=100)
        self.assertEqual([m["text"] for m in page["messages"] if m["kind"] == "text"], ["Earlier question", "Latest answer"])
        self.assertFalse(page["more"])

    def test_forward_scan_marks_more_data_even_when_no_messages_fit_in_the_scan(self):
        context = json.dumps({"type": "session_meta", "payload": {"context": "x" * (conversations.MAX_SCAN + 1)}})
        wrote = [context, claude_line("assistant", [{"type": "text", "text": "hello"}], "done")]
        write_lines(self.path, wrote)
        first = conversations.read_page(self.path, "claude", after=0)
        self.assertEqual(first["messages"], [])
        self.assertTrue(first["more_after"])
        second = conversations.read_page(self.path, "claude", after=first["end"])
        self.assertEqual([m["text"] for m in second["messages"]], ["hello"])
        self.assertFalse(second["more_after"])


class LocatingTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name).resolve()
        self.outside = self.home / "elsewhere"
        self.outside.mkdir()

    def claude_file(self, account=".claude", folder="/work/app", name="s.jsonl"):
        path = self.home / account / "projects" / conversations.project_slug(folder) / name
        write_lines(path, numbered_claude(2))
        return path

    def test_slug(self):
        self.assertEqual(conversations.project_slug("/Users/a b/my_app.v2"), "-Users-a-b-my-app-v2")

    def test_hook_transcript_in_an_account_is_accepted(self):
        path = self.claude_file(account=".claude-work")
        report = json.dumps({"agent": "claude", "transcript": str(path)})
        self.assertEqual(conversations.locate_claude(self.home, report, "/nowhere", None), path)

    def test_path_outside_the_account_folders_is_refused(self):
        stray = self.outside / "x.jsonl"
        write_lines(stray, numbered_claude(1))
        (self.home / ".claude" / "projects").mkdir(parents=True)
        for path in (stray, self.home / ".claude" / "settings.json", "relative/x.jsonl", self.home / ".claude" / "projects"):
            report = json.dumps({"agent": "claude", "transcript": str(path)})
            self.assertIsNone(conversations.locate_claude(self.home, report, "/work/app", time.time() - 99), str(path))

    def test_traversal_and_other_account_like_names_are_refused(self):
        real = self.claude_file()
        sneaky = str(real.parent / ".." / ".." / ".." / "elsewhere" / "x.jsonl")
        write_lines(self.outside / "x.jsonl", numbered_claude(1))
        self.assertIsNone(conversations.accept(sneaky, "claude", self.home))
        lookalike = self.home / ".claudette" / "projects" / "p" / "x.jsonl"
        write_lines(lookalike, numbered_claude(1))
        self.assertIsNone(conversations.accept(lookalike, "claude", self.home))

    def test_symlinks_are_refused(self):
        real = self.claude_file()
        target = self.outside / "secret.jsonl"
        write_lines(target, numbered_claude(1))
        link = real.parent / "link.jsonl"
        link.symlink_to(target)
        self.assertIsNone(conversations.accept(link, "claude", self.home))
        inside = real.parent / "inside.jsonl"
        inside.symlink_to(real)
        self.assertIsNone(conversations.accept(inside, "claude", self.home))
        folder = self.home / ".claude" / "projects" / "linked"
        folder.symlink_to(self.outside)
        self.assertIsNone(conversations.accept(folder / "secret.jsonl", "claude", self.home))
        self.assertEqual(conversations.accept(real, "claude", self.home), real)

    def test_fallback_picks_the_newest_file_modified_after_the_agent_started(self):
        old = self.claude_file(name="old.jsonl")
        new = self.claude_file(account=".claude-work", name="new.jsonl")
        newer = self.claude_file(name="newer.jsonl")
        now = time.time()
        os.utime(old, (now - 1000, now - 1000))
        os.utime(new, (now - 10, now - 10))
        os.utime(newer, (now - 5, now - 5))
        self.assertEqual(conversations.locate_claude(self.home, "", "/work/app", now - 100), newer)
        self.assertIsNone(conversations.locate_claude(self.home, "", "/work/app", now + 100))
        self.assertIsNone(conversations.locate_claude(self.home, "", "/work/other", now - 100))
        self.assertIsNone(conversations.locate_claude(self.home, "", "/work/app", None))

    def test_codex_rollout_by_thread_id(self):
        path = self.home / ".codex-account1" / "sessions" / "2026" / "11" / "27" / f"rollout-2026-11-27T07-44-53-{THREAD}.jsonl"
        write_lines(path, [])
        self.assertEqual(conversations.locate_codex(self.home, THREAD), path)
        self.assertIsNone(conversations.locate_codex(self.home, "0192a1b2-c3d4-4e5f-8a6b-000000000000"))
        self.assertIsNone(conversations.locate_codex(self.home, "../*"))
        self.assertIsNone(conversations.locate_codex(self.home, None))
        path.unlink()
        path.symlink_to(self.outside)
        self.assertIsNone(conversations.locate_codex(self.home, THREAD))

    def test_claude_conversation_by_process_file(self):
        mine = self.claude_file(account=".claude-work", name="0192a1b2-c3d4-4e5f-8a6b-000000000001.jsonl")
        self.claude_file(account=".claude-work", name="0192a1b2-c3d4-4e5f-8a6b-000000000002.jsonl")
        sessions = self.home / ".claude-work" / "sessions"
        sessions.mkdir()
        started = 1_800_000_000.0

        def record(**changes):
            body = {"pid": 4242, "sessionId": mine.stem, "cwd": "/work/app", "startedAt": int(started * 1000) + 900}
            (sessions / "4242.json").write_text(json.dumps({**body, **changes}))

        record()
        self.assertEqual(conversations.locate_claude_by_process(self.home, 4242, started), mine)
        self.assertFalse(conversations.claude_busy(self.home, 4242, started))
        record(status="busy")
        self.assertTrue(conversations.claude_busy(self.home, 4242, started))
        self.assertFalse(conversations.claude_busy(self.home, 4242, started + 3600))
        record(status="idle")
        self.assertFalse(conversations.claude_busy(self.home, 4242, started))
        self.assertIsNone(conversations.locate_claude_by_process(self.home, 4243, started))
        # The same process id from an earlier run of Claude Code.
        self.assertIsNone(conversations.locate_claude_by_process(self.home, 4242, started + 3600))
        for wrong in ({"pid": 1}, {"sessionId": "../../x"}, {"cwd": "/work/none"}, {"startedAt": "soon"}):
            record(**wrong)
            self.assertIsNone(conversations.locate_claude_by_process(self.home, 4242, started), wrong)

    def test_codex_rollout_by_start_time_and_folder(self):
        from datetime import datetime
        started = datetime(2026, 11, 30, 15, 42, 53).timestamp()
        sessions = self.home / ".codex-account1" / "sessions" / "2026" / "11" / "30"

        def rollout(clock, identity, **meta):
            path = sessions / f"rollout-2026-11-30T{clock}-0192a1b2-c3d4-4e5f-8a6b-{identity:012d}.jsonl"
            write_lines(path, [json.dumps({"type": "session_meta", "payload": {"id": "x", **meta}})])
            return path

        mine = rollout("15-43-06", 1, cwd="/work/app")
        rollout("15-42-55", 2, cwd="/work/other")
        rollout("15-42-54", 3, cwd="/work/app", agent_path="/root/worker")
        rollout("11-40-21", 4, cwd="/work/app")
        self.assertEqual(conversations.locate_codex_by_start(self.home, started, "/work/app"), mine)
        closer = rollout("15-42-58", 5, cwd="/work/app")
        self.assertEqual(conversations.locate_codex_by_start(self.home, started, "/work/app"), closer)
        self.assertIsNone(conversations.locate_codex_by_start(self.home, started, "/work/none"))
        self.assertIsNone(conversations.locate_codex_by_start(self.home, started + 3600, "/work/app"))


class ReporterTranscriptTests(unittest.TestCase):
    def test_claude_hook_stores_an_absolute_transcript_path(self):
        event = {"session_id": "s1", "hook_event_name": "UserPromptSubmit", "transcript_path": "/home/x/.claude/projects/p/s1.jsonl"}
        state = report_codex_activity.update(None, event, None, agent="claude")
        self.assertEqual(state["transcript"], event["transcript_path"])
        for bad in ("relative.jsonl", "/" + "a" * 1100, 5, None):
            state = report_codex_activity.update(None, {**event, "transcript_path": bad}, None, agent="claude")
            self.assertNotIn("transcript", state)

    def test_codex_state_has_no_transcript(self):
        event = {"session_id": "s1", "hook_event_name": "UserPromptSubmit", "transcript_path": "/x/y.jsonl"}
        self.assertNotIn("transcript", report_codex_activity.update(None, event, None, agent="codex"))

    def test_transcript_never_reaches_the_inventory(self):
        report = json.dumps({"session": "s1", "agent": "claude", "state": "running", "subagents": [],
                             "timestamp": int(time.time()), "transcript": "/home/x/.claude/projects/p/s1.jsonl"})
        roster = terminal_host.agent_roster(report, "claude")
        self.assertEqual(roster["agent_name"], "claude")
        self.assertNotIn("transcript", json.dumps(roster))
        self.assertNotIn("projects", json.dumps(roster))
        self.assertEqual(conversations.transcript_from_report(report), "/home/x/.claude/projects/p/s1.jsonl")
        activity = terminal_host.agent_activity(report, "claude")
        self.assertNotIn("transcript", json.dumps(activity))

    def test_session_payload_flags_conversations(self):
        def payload(**fields):
            return terminal_host.Session("s", "$1", "g", "n", 1, 0, **fields).payload()
        self.assertTrue(payload(agent_name="claude")["conversation"])
        self.assertTrue(payload(agent_name="codex")["conversation"])
        self.assertNotIn("conversation", payload(agent_name="gemini"))
        self.assertNotIn("conversation", payload())
        self.assertNotIn("conversation", payload(agent_name="claude", kind="iterm2"))
        self.assertNotIn("conversation", payload(agent_name="claude", kind="login"))


def tool_use(identity, name, arguments, call, **extra):
    """An assistant record the way Claude Code writes it: one content block per line, stop_reason `tool_use`."""
    return json.dumps({"type": "assistant", "uuid": identity, "timestamp": "2026-01-01T00:00:05Z",
                       "message": {"role": "assistant", "stop_reason": "tool_use",
                                   "content": [{"type": "tool_use", "id": call, "name": name, "input": arguments}]}, **extra})


def tool_answer(identity, call, text, **block):
    return claude_line("user", [{"type": "tool_result", "tool_use_id": call, "content": text, **block}], identity)


def ended(identity, text="done"):
    return json.dumps({"type": "assistant", "uuid": identity, "timestamp": "2026-01-01T00:00:09Z",
                       "message": {"role": "assistant", "stop_reason": "end_turn", "content": [{"type": "text", "text": text}]}})


class LiveStateTests(unittest.TestCase):
    def live(self, agent, *lines):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "t.jsonl"
            write_lines(path, list(lines))
            return conversations.read_live(path, agent)

    def test_claude_tool_call_without_result_is_open(self):
        live = self.live(
            "claude",
            claude_line("user", "please run the tests", "p1"),
            tool_use("a1", "Read", {"file_path": "/x/a.swift"}, "toolu_1"),
            tool_answer("r1", "toolu_1", "contents"),
            tool_use("a2", "Bash", {"command": "npm test", "description": "Run tests"}, "toolu_2"),
        )
        self.assertTrue(live["turn_open"])
        self.assertEqual([(call["call"], call["name"]) for call in live["calls"]], [("toolu_2", "Bash")])
        self.assertEqual(json.loads(live["calls"][0]["input"])["command"], "npm test")
        self.assertEqual(live["calls"][0]["time"], "2026-01-01T00:00:05Z")

    def test_parallel_calls_report_only_the_unanswered_ones(self):
        live = self.live(
            "claude",
            claude_line("user", "go", "p1"),
            tool_use("a1", "Read", {"file_path": "/a"}, "t1"),
            tool_use("a2", "Read", {"file_path": "/b"}, "t2"),
            tool_use("a3", "Read", {"file_path": "/c"}, "t3"),
            tool_answer("r1", "t2", "b"),
        )
        self.assertEqual([call["call"] for call in live["calls"]], ["t1", "t3"])

    def test_partial_turn_with_only_text_is_open_without_calls(self):
        live = self.live(
            "claude",
            claude_line("user", "explain", "p1"),
            json.dumps({"type": "assistant", "uuid": "a1", "message": {"stop_reason": None, "content": [{"type": "text", "text": "First part"}]}}),
        )
        self.assertEqual(live["turn_open"], True)
        self.assertEqual(live["calls"], [])

    def test_finished_turn_is_closed_and_forgets_old_calls(self):
        live = self.live(
            "claude",
            claude_line("user", "go", "p1"),
            tool_use("a1", "Bash", {"command": "sleep 1"}, "t1"),
            ended("a9"),
        )
        self.assertEqual(live["turn_open"], False)
        self.assertEqual(live["calls"], [])
        closed = self.live("claude", claude_line("user", "go", "p1"), tool_use("a1", "Bash", {"command": "x"}, "t1"),
                           json.dumps({"type": "system", "subtype": "turn_duration", "uuid": "d1"}))
        self.assertEqual(closed["turn_open"], False)

    def test_interrupted_turn_is_closed(self):
        live = self.live(
            "claude",
            claude_line("user", "go", "p1"),
            tool_use("a1", "Bash", {"command": "sleep 99"}, "t1"),
            claude_line("user", [{"type": "text", "text": "[Request interrupted by user for tool use]"}], "i1"),
        )
        self.assertEqual(live["turn_open"], False)
        self.assertEqual(live["calls"], [])

    def test_a_new_prompt_starts_a_new_turn_with_no_old_calls(self):
        live = self.live(
            "claude",
            tool_use("a0", "Bash", {"command": "old"}, "t0"),
            claude_line("user", "next question", "p2"),
        )
        self.assertEqual(live["turn_open"], True)
        self.assertEqual(live["calls"], [])

    def test_sidechain_records_are_ignored(self):
        live = self.live(
            "claude",
            claude_line("user", "go", "p1"),
            tool_use("s1", "Bash", {"command": "inner"}, "ts", isSidechain=True),
        )
        self.assertEqual(live["calls"], [])

    def test_half_written_last_line_is_ignored(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "t.jsonl"
            write_lines(path, [claude_line("user", "go", "p1"), tool_use("a1", "Bash", {"command": "ls"}, "t1")],
                        trailing=b'{"type":"assistant","message":{"con')
            live = conversations.read_live(path, "claude")
        self.assertEqual([call["call"] for call in live["calls"]], ["t1"])

    def test_codex_open_call_and_turn_events(self):
        started = codex_line({"type": "task_started", "turn_id": "x"}, "event_msg")
        call = codex_line({"type": "function_call", "name": "exec_command", "call_id": "c1", "arguments": '{"cmd":"swift build"}'})
        output = codex_line({"type": "function_call_output", "call_id": "c1", "output": "ok"})
        second = codex_line({"type": "custom_tool_call", "name": "exec", "call_id": "c2", "input": "text(1)"})
        live = self.live("codex", started, call, output, second)
        self.assertTrue(live["turn_open"])
        self.assertEqual([(c["call"], c["name"]) for c in live["calls"]], [("c2", "exec")])
        complete = codex_line({"type": "task_complete", "turn_id": "x"}, "event_msg")
        done = self.live("codex", started, call, complete)
        self.assertEqual((done["turn_open"], done["calls"]), (False, []))
        aborted = self.live("codex", started, call, codex_line({"type": "turn_aborted"}, "event_msg"))
        self.assertFalse(aborted["turn_open"])

    def test_unknown_agent_has_no_live_state(self):
        self.assertIsNone(self.live("gemini", "{}"))


class ToolResultFlagTests(unittest.TestCase):
    def results(self, *lines):
        return [m for number, line in enumerate(lines) for m in conversations.normalise("claude", line.encode(), number * 100)]

    def test_agent_flagged_and_exit_code_failures_are_marked(self):
        found = self.results(
            tool_answer("r1", "t1", "Exit code 2\nboom", is_error=True),
            tool_answer("r2", "t2", "Exit code 0\nfine"),
            tool_answer("r3", "t3", "Exit code 1\nfailed"),
            tool_answer("r4", "t4", "plain output"),
        )
        self.assertEqual([bool(m.get("error")) for m in found], [True, False, True, False])

    def test_partial_turn_shows_each_block_as_it_lands(self):
        # Claude writes one line per content block; the first page already shows the text and the open call.
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "t.jsonl"
            write_lines(path, [claude_line("user", "go", "p1"),
                               json.dumps({"type": "assistant", "uuid": "a1", "message": {"stop_reason": None, "content": [{"type": "text", "text": "Looking now"}]}}),
                               tool_use("a2", "Grep", {"pattern": "TODO"}, "t1")])
            page = conversations.read_page(path, "claude")
        self.assertEqual([(m["kind"], m["text"][:11]) for m in page["messages"]],
                         [("text", "go"), ("text", "Looking now"), ("tool_call", '{"pattern":')])


class WaitTests(unittest.TestCase):
    def test_lines_after_requires_a_complete_line(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "t.jsonl"
            write_lines(path, ["{}"])
            end = path.stat().st_size
            self.assertFalse(conversations.has_lines_after(path, end))
            with open(path, "ab") as stream:
                stream.write(b'{"half')
            self.assertFalse(conversations.has_lines_after(path, end))
            with open(path, "ab") as stream:
                stream.write(b'":1}\n')
            self.assertTrue(conversations.has_lines_after(path, end))


if __name__ == "__main__":
    unittest.main()
