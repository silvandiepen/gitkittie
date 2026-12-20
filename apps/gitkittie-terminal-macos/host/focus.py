"""What an agent session is working on: one short line the sidebar shows under the session's name.

Three sources, in this order:

1. the agent itself, through `gitkittie-focus "text"` (stored on the agent's own tmux pane);
2. the agent's own plan in its transcript: Claude Code's latest TodoWrite and Codex's latest update_plan, the item that
   is in progress;
3. the latest prompt the person sent, first line.

The agent's own line counts only while it is newer than the latest prompt: a new prompt clears it and the agent is
expected to set a new one. A plan beats a prompt. Transcripts are read incrementally: the first look reads the last
megabyte backwards (up to DEEP_SCAN when no prompt is in it yet), later looks read only the complete lines appended since.
A compaction summary and text the harness sends in the person's place (`<task-notification>` and the like) are not prompts.

This module also is the `gitkittie-focus` command (`python focus.py "text"`): the command itself needs only the standard
library; `conversations` (the line readers) is imported when a transcript is read.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import stat
import subprocess
import sys
import threading
import time
from datetime import datetime
from pathlib import Path

OPTION = "@gitkittie_focus"
MAX_LENGTH = 80
SHIM_NAME = "gitkittie-focus"
ENV_NAME = "GITKITTIE_FOCUS"
SEED_SCAN = 1024 * 1024
MAX_FILES = 64
# A long session can bury its latest prompt under megabytes of tool output; the first look goes further back for it.
DEEP_SCAN = 32 * 1024 * 1024
# Text the agent's harness sends in the person's place (a background task's notice, an answer form): `<tag>` first.
HARNESS_WRAPPER = re.compile(r"\s*<[a-z][a-z0-9_-]*>")
LOCATE_SECONDS = 15.0
NO_PLAN = object()


def sanitize(value):
    """One printable line of at most MAX_LENGTH characters, or None when nothing is left."""
    if not isinstance(value, str):
        return None
    text = " ".join("".join(char if char.isprintable() else " " for char in value).split())
    if not text:
        return None
    return text if len(text) <= MAX_LENGTH else text[:MAX_LENGTH - 1].rstrip() + "…"


def first_line(value):
    """The first non-empty line of a prompt, sanitized."""
    if not isinstance(value, str):
        return None
    for line in value.splitlines():
        if (text := sanitize(line)) is not None:
            return text
    return None


def stamp(value):
    """Epoch seconds of an ISO timestamp from a transcript, or None."""
    if not isinstance(value, str):
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def parse_report(raw):
    """(text, epoch seconds) from the pane option the CLI writes, or None."""
    if not isinstance(raw, str) or not raw.startswith("{") or len(raw) > 1024:
        return None
    try:
        body = json.loads(raw)
    except (ValueError, RecursionError):
        return None
    if not isinstance(body, dict):
        return None
    text, at = sanitize(body.get("text")), body.get("at")
    if text is None or isinstance(at, bool) or not isinstance(at, (int, float)) or not 0 <= at <= 99_999_999_999:
        return None
    return text, float(at)


# Reading the agent's own plan and the person's prompts from a transcript

def claude_plan(record):
    """The in-progress step of a Claude Code TodoWrite record: (text or None, time), or None for another record."""
    if record.get("type") != "assistant" or record.get("isSidechain"):
        return None
    body = record.get("message")
    content = body.get("content") if isinstance(body, dict) else None
    for block in reversed(content) if isinstance(content, list) else ():
        if not (isinstance(block, dict) and block.get("type") == "tool_use" and block.get("name") == "TodoWrite"):
            continue
        todos = block.get("input", {}).get("todos") if isinstance(block.get("input"), dict) else None
        todos = todos if isinstance(todos, list) else []
        for item in todos:
            if isinstance(item, dict) and item.get("status") == "in_progress":
                text = sanitize(item.get("activeForm")) or sanitize(item.get("content"))
                if text:
                    return text, stamp(record.get("timestamp"))
        return None, stamp(record.get("timestamp"))
    return None


def codex_plan(record):
    """The in-progress step of a Codex update_plan call: (text or None, time), or None for another record."""
    payload = record.get("payload")
    if (record.get("type") != "response_item" or not isinstance(payload, dict)
            or payload.get("type") != "function_call" or payload.get("name") != "update_plan"):
        return None
    arguments = payload.get("arguments")
    try:
        arguments = json.loads(arguments) if isinstance(arguments, str) else arguments
    except (ValueError, RecursionError):
        return None
    steps = arguments.get("plan") if isinstance(arguments, dict) else None
    for step in steps if isinstance(steps, list) else ():
        if isinstance(step, dict) and step.get("status") == "in_progress":
            text = sanitize(step.get("step"))
            if text:
                return text, stamp(record.get("timestamp"))
    return None, stamp(record.get("timestamp"))


def prompt_of(agent, record, start):
    """(first line, time) of a prompt the person sent, or None. The harness's own wrappers are not prompts."""
    import conversations
    if record.get("isCompactSummary"):
        return None
    read = conversations.claude_messages if agent == "claude" else conversations.codex_messages
    for item in read(record, start):
        if item["role"] == "user" and item["kind"] == "text" and not HARNESS_WRAPPER.match(item["text"]):
            if (text := first_line(item["text"])) is not None:
                return text, stamp(record.get("timestamp"))
    return None


class Found:
    """What one transcript says so far: its latest plan step (None when no step is in progress) and prompt."""

    def __init__(self):
        self.plan_seen = False
        self.plan = None
        self.prompt = None

    def snapshot(self):
        return {"plan": self.plan, "prompt": self.prompt}

    def take(self, agent, record, start, *, newest_first):
        """Fold one record in. Reading newest first, a fact already found is the newer one and stays."""
        plan = (claude_plan if agent == "claude" else codex_plan)(record) if not (newest_first and self.plan_seen) else None
        if plan is not None:
            self.plan_seen = True
            self.plan = plan if plan[0] else None
        if newest_first and self.prompt is not None:
            return
        if (prompt := prompt_of(agent, record, start)) is not None:
            self.prompt = prompt

    @property
    def complete(self):
        return self.plan_seen and self.prompt is not None


class TranscriptFocus:
    """Keeps, per transcript file, what was found and how far it was read, so a growing file costs only its new lines."""

    def __init__(self):
        self.lock = threading.Lock()
        self.files = {}
        self.located = {}

    def read(self, path, agent):
        """{"plan": (text, time) | None, "prompt": (text, time) | None} for the transcript, or None when unreadable."""
        import conversations
        if agent not in conversations.AGENTS:
            return None
        try:
            status = os.stat(path)
        except OSError:
            return None
        with self.lock:
            entry = self.files.get(path)
            if entry is not None and entry["identity"] == (status.st_dev, status.st_ino) and entry["size"] <= status.st_size:
                if entry["size"] == status.st_size:
                    return entry["found"].snapshot()
                found, offset = entry["found"], entry["offset"]
            else:
                found, offset = None, None
            try:
                with open(path, "rb") as raw:
                    reader = conversations._Counting(raw)
                    top = reader.last_newline_end(reader.size())
                    if found is None:
                        found = Found()
                        for start, body, _ in conversations.lines_backward(reader, top):
                            if found.complete or top - start >= (SEED_SCAN if found.prompt is not None else DEEP_SCAN):
                                break
                            self.fold(found, agent, body, start, newest_first=True)
                    else:
                        for start, body, end in conversations.lines_forward(reader, offset):
                            self.fold(found, agent, body, start, newest_first=False)
            except OSError:
                self.files.pop(path, None)
                return None
            if len(self.files) >= MAX_FILES and path not in self.files:
                del self.files[next(iter(self.files))]
            self.files[path] = {"identity": (status.st_dev, status.st_ino), "size": status.st_size, "offset": top,
                                "found": found}
            return found.snapshot()

    def transcript(self, agent, report, thread, home, pane_pid="", terminal="", folder=None):
        """The agent's transcript path, or None. Found as the chat finds it (`conversations.locate_transcript`): the hook
        report when there is one, else the pane's own process. A process search costs tens of milliseconds and the
        sidebar asks every few seconds, so each answer, a miss too, is kept for LOCATE_SECONDS."""
        import conversations
        key = (agent, report, thread, str(pane_pid or ""), terminal, folder)
        now = time.monotonic()
        with self.lock:
            hit = self.located.get(key)
        if hit is not None and now - hit[1] < LOCATE_SECONDS and (hit[0] is None or hit[0].is_file()):
            return hit[0]
        found = conversations.locate_transcript(agent, home, report, thread, pane_pid, terminal, folder)
        with self.lock:
            if len(self.located) >= MAX_FILES:
                self.located.clear()
            self.located[key] = (found, now)
        return found

    def working_on(self, agent, report, thread, raw_focus, home, pane_pid="", terminal="", folder=None):
        """The session's `working_on`, `working_on_source` and `working_on_at` fields; empty when there is nothing to say."""
        found = None
        if agent in ("claude", "codex"):
            path = self.transcript(agent, report, thread, home, pane_pid, terminal, folder)
            found = self.read(str(path), agent) if path else None
        chosen = resolve(parse_report(raw_focus), found)
        if chosen is None:
            return {}
        text, source, at = chosen
        return {"working_on": text, "working_on_source": source, **({"working_on_at": int(at)} if at is not None else {})}

    @staticmethod
    def fold(found, agent, body, start, *, newest_first):
        if body is None:
            return
        # Most lines are tool results and replies; only these three kinds can matter.
        if b"TodoWrite" not in body and b"update_plan" not in body and b'"user"' not in body:
            return
        try:
            record = json.loads(body)
        except (ValueError, RecursionError):
            return
        if isinstance(record, dict):
            try:
                found.take(agent, record, start, newest_first=newest_first)
            except (AttributeError, TypeError, KeyError):
                return


def resolve(reported, found):
    """(text, source, epoch seconds) for the session, or None.

    `reported` is the agent's own (text, time); `found` is what `TranscriptFocus.read` returned, or None.
    """
    plan = found.get("plan") if found else None
    prompt = found.get("prompt") if found else None
    if reported is not None and (prompt is None or prompt[1] is None or reported[1] >= prompt[1]):
        return reported[0], "agent", reported[1]
    if plan is not None:
        return plan[0], "plan", plan[1]
    if prompt is not None:
        return prompt[0], "prompt", prompt[1]
    return None


# The `gitkittie-focus` command

def report(text, tmux="tmux", *, now=None):
    """Store the agent's focus on its own tmux pane. An empty text clears it. Returns the stored text or None."""
    pane = os.environ.get("TMUX_PANE", "")
    if not re.fullmatch(r"%[0-9]+", pane) or not os.environ.get("TMUX"):
        raise SystemExit("gitkittie-focus works inside an Agents session (no tmux pane found).")
    clean = sanitize(text)
    arguments = [tmux, "set-option", "-p", "-t", pane]
    if clean is None:
        arguments += ["-u", OPTION]
    else:
        arguments += [OPTION, json.dumps({"text": clean, "at": round(now if now is not None else time.time(), 3)},
                                         ensure_ascii=False, separators=(",", ":"))]
    try:
        subprocess.run(arguments, check=True, capture_output=True, text=True, timeout=2)
    except (OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"gitkittie-focus could not reach tmux: {type(error).__name__}")
    return clean


def main(arguments=None, *, tmux="tmux"):
    parser = argparse.ArgumentParser(prog=SHIM_NAME, description="Tell the Agents sidebar what this session is working on.")
    parser.add_argument("--tmux", default=tmux, help="tmux executable if it is outside PATH")
    parser.add_argument("--clear", action="store_true", help="remove the line")
    parser.add_argument("text", nargs="*", help=f"what you are working on, at most {MAX_LENGTH} characters")
    args = parser.parse_args(arguments)
    if not args.clear and not args.text:
        parser.error("say what you are working on, or use --clear")
    stored = report("" if args.clear else " ".join(args.text), args.tmux)
    print(f"Focus: {stored}" if stored else "Focus cleared")


def entry_point():
    """The command words that run this module's command line: the bundled helper, or this file with Python."""
    if getattr(sys, "_MEIPASS", None):
        return [sys.executable, "focus"]
    return [sys.executable, str(Path(__file__).resolve())]


def install_shim(folder, tmux, entry=None):
    """Write the `gitkittie-focus` command into `folder`. Returns its path. Rewritten only when it changed."""
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    path = folder / SHIM_NAME
    script = f"#!/bin/sh\nexec {shlex.join([*(entry or entry_point()), '--tmux', str(tmux)])} \"$@\"\n"
    try:
        if path.read_text() == script and path.stat().st_mode & stat.S_IXUSR:
            return path
    except OSError:
        pass
    temporary = path.with_name(f".{SHIM_NAME}.tmp")
    temporary.write_text(script)
    temporary.chmod(0o700)
    os.replace(temporary, path)
    return path


if __name__ == "__main__":
    main()
