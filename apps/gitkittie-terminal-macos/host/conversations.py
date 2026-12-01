"""Read the Claude Code or Codex conversation behind a tmux session, one bounded page at a time.

Conversation files can be hundreds of megabytes and a single record can be megabytes, so nothing here
reads a whole file: pages are read backwards from a byte offset (or forwards for new records) and only
complete lines are used.
"""
from __future__ import annotations

import json
from datetime import datetime
import re
from pathlib import Path

import psutil

import agent_launch
from report_codex_activity import agent_on_terminal, process_details

DEFAULT_LIMIT = 40
MAX_LIMIT = 100
MAX_SCAN = 512 * 1024
CODEX_MAX_SCAN = 8 * 1024 * 1024
MAX_LINE = 2 * 1024 * 1024
CHUNK = 64 * 1024
MAX_TEXT = 48 * 1024
MAX_CALL = 2 * 1024
MAX_RESULT = 8 * 1024
MAX_TRANSCRIPT_PATH = 1024
LARGE_RECORD = "A very large record was skipped"
THREAD = re.compile(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
AGENTS = ("claude", "codex")

# Blocks the harness adds to a Claude user turn. A turn made only of these is not shown.
CLAUDE_WRAPPERS = ("local-command-caveat", "local-command-stdout", "local-command-stderr", "command-name",
                   "command-message", "command-args", "system-reminder", "ide_opened_file", "ide_selection",
                   "user-prompt-submit-hook")
WRAPPER = re.compile(r"\s*<(" + "|".join(CLAUDE_WRAPPERS) + r")>.*?</\1>", re.DOTALL)
# Context Codex injects as user messages.
CODEX_CONTEXT = re.compile(
    r"\s*(?:<(?:environment_context|user_instructions|user_action|permissions|collaboration_mode|INSTRUCTIONS"
    r"|turn_aborted|skill|subagent_notification)[\s>/]|#\s*AGENTS\.md instructions for )")


class NotFound(Exception):
    pass


class BadOffset(ValueError):
    pass


# Locating the file

def account_roots(agent, home, subfolder):
    roots = []
    for folder in agent_launch.account_folders(agent_launch.AGENTS[agent], home):
        try:
            roots.append((folder.resolve() / subfolder).resolve())
        except OSError:
            continue
    return roots


def accept(path, agent, home):
    """Return the real path when it is a regular, non-symlink file inside an account's conversation folder."""
    try:
        candidate = Path(path)
        if not candidate.is_absolute() or candidate.is_symlink() or not candidate.is_file():
            return None
        resolved = candidate.resolve(strict=True)
        if resolved.is_symlink() or not resolved.is_file() or resolved.suffix != ".jsonl":
            return None
    except (OSError, RuntimeError, ValueError):
        return None
    subfolder = "projects" if agent == "claude" else "sessions"
    return resolved if any(resolved.is_relative_to(root) for root in account_roots(agent, home, subfolder)) else None


def project_slug(folder):
    return re.sub(r"[^A-Za-z0-9]", "-", str(folder))


def claude_started(pane_pid, terminal):
    """Start time of the Claude process on this pane's terminal, or None."""
    try:
        pane = psutil.Process(pane_pid)
        for process in [pane, *pane.children(recursive=True)]:
            if agent_on_terminal(process_details(process.pid), "claude", terminal):
                return process.create_time()
    except psutil.Error:
        return None
    return None


def transcript_from_report(report):
    if not isinstance(report, str) or not report.startswith("{"):
        return None
    try:
        body = json.loads(report)
    except (ValueError, RecursionError):
        return None
    if not isinstance(body, dict) or body.get("agent") != "claude":
        return None
    path = body.get("transcript")
    return path if isinstance(path, str) and 0 < len(path) <= MAX_TRANSCRIPT_PATH else None


def locate_claude(home, report, folder, started):
    if (path := transcript_from_report(report)) is not None:
        return accept(path, "claude", home)
    if not folder or started is None:
        return None
    slug = project_slug(folder)
    newest = None
    for root in account_roots("claude", home, "projects"):
        try:
            candidates = list((root / slug).glob("*.jsonl"))
        except OSError:
            continue
        for candidate in candidates:
            try:
                modified = candidate.stat().st_mtime
            except OSError:
                continue
            if modified >= started and (newest is None or modified > newest[0]):
                newest = (modified, candidate)
    return accept(newest[1], "claude", home) if newest else None


def locate_codex(home, thread):
    if not isinstance(thread, str) or not THREAD.fullmatch(thread):
        return None
    found = []
    for root in account_roots("codex", home, "sessions"):
        try:
            found.extend((path.stat().st_mtime, path) for path in root.glob(f"*/*/*/rollout-*-{thread}.jsonl"))
        except OSError:
            continue
    for _, path in sorted(found, reverse=True):
        if (accepted := accept(path, "codex", home)) is not None:
            return accepted
    return None


ROLLOUT_NAME = re.compile(r"rollout-(\d{4})-(\d{2})-(\d{2})T(\d{2})-(\d{2})-(\d{2})-")
FIRST_RECORD = 1024 * 1024


def codex_launch(pane_pid, terminal):
    """Start time and working folder of the Codex process on this pane's terminal, or None."""
    try:
        pane = psutil.Process(pane_pid)
        for process in [pane, *pane.children(recursive=True)]:
            if agent_on_terminal(process_details(process.pid), "codex", terminal):
                return process.create_time(), process.cwd()
    except (psutil.Error, OSError):
        return None
    return None


def rollout_folder(path):
    """The folder a Codex conversation was started in, or None for a subagent's or unreadable file."""
    try:
        with path.open("rb") as stream:
            line = stream.readline(FIRST_RECORD)
        body = json.loads(line)
    except (OSError, ValueError, RecursionError):
        return None
    payload = body.get("payload") if isinstance(body, dict) else None
    if not isinstance(payload, dict) or body.get("type") != "session_meta" or "agent_path" in payload:
        return None
    folder = payload.get("cwd")
    return folder if isinstance(folder, str) else None


def locate_codex_by_start(home, started, folder):
    """A Codex session started without a known thread: its file is named after the moment it started."""
    best = None
    days = {datetime.fromtimestamp(started + shift).strftime("%Y/%m/%d") for shift in (0, 180)}
    for root in account_roots("codex", home, "sessions"):
        for day in days:
            try:
                candidates = list((root / day).glob("rollout-*.jsonl"))
            except OSError:
                continue
            for candidate in candidates:
                match = ROLLOUT_NAME.match(candidate.name)
                if match is None:
                    continue
                try:
                    delay = datetime(*map(int, match.groups())).timestamp() - started
                except (ValueError, OverflowError):
                    continue
                if -5 <= delay <= 180 and (best is None or abs(delay) < best[0]) and rollout_folder(candidate) == folder:
                    best = (abs(delay), candidate)
    return accept(best[1], "codex", home) if best else None


# Reading pages

def lines_backward(reader, top):
    """Yield (start, body, end) for each complete line before `top`, newest first. Body is None when oversized."""
    position, carried, carried_length, oversized = top, b"", 0, False
    end = top
    while position > 0:
        size = min(CHUNK, position)
        position -= size
        reader.seek(position)
        chunk = reader.read(size)
        while (index := chunk.rfind(b"\n")) >= 0:
            segment = chunk[index + 1:]
            length = len(segment) + carried_length
            start = position + index + 1
            if oversized or length > MAX_LINE:
                yield start, None, end
            else:
                yield start, segment + carried, end
            end = start
            carried, carried_length, oversized = b"", 0, False
            chunk = chunk[:index]
        carried_length += len(chunk)
        if oversized or carried_length > MAX_LINE:
            carried, oversized = b"", True
        else:
            carried = chunk + carried
    if end > 0 or carried_length:
        yield 0, (None if oversized else carried), end


def lines_forward(reader, position):
    """Yield (start, body, end) for each complete line from `position`. A partial last line is ignored."""
    reader.seek(position)
    carried, carried_length, oversized, start = [], 0, False, position
    while chunk := reader.read(CHUNK):
        offset = 0
        while (index := chunk.find(b"\n", offset)) >= 0:
            segment = chunk[offset:index]
            end = start + carried_length + len(segment) + 1
            if oversized or carried_length + len(segment) > MAX_LINE:
                yield start, None, end
            else:
                yield start, b"".join(carried) + segment, end
            start, carried, carried_length, oversized, offset = end, [], 0, False, index + 1
        rest = chunk[offset:]
        carried_length += len(rest)
        if oversized or carried_length > MAX_LINE:
            carried, oversized = [], True
        else:
            carried.append(rest)


def cut(value, limit):
    if len(value) * 4 <= limit:
        return value, False
    raw = value.encode("utf-8", "replace")
    if len(raw) <= limit:
        return value, False
    return raw[:limit].decode("utf-8", "ignore"), True


def message(identity, role, kind, text, *, time=None, name=None, call=None, limit=MAX_TEXT):
    text, truncated = cut(text, limit)
    result = {"id": identity, "role": role, "kind": kind, "text": text}
    if name:
        result["name"] = name[:120]
    if call:
        result["call"] = call[:200]
    if isinstance(time, str) and 0 < len(time) <= 40:
        result["time"] = time
    if truncated:
        result["truncated"] = True
    return result


def compact(value, limit):
    if isinstance(value, str):
        text = value
        if len(text) <= 65536:
            try:
                text = json.dumps(json.loads(text), ensure_ascii=False, separators=(",", ":"))
            except (ValueError, RecursionError):
                pass
    else:
        try:
            text = json.dumps(value, ensure_ascii=False, separators=(",", ":"))
        except (ValueError, TypeError, RecursionError):
            text = str(value)
    return text


def tool_call(identity, name, arguments, call, time):
    return message(identity, "tool", "tool_call", compact(arguments, MAX_CALL), time=time,
                   name=name if isinstance(name, str) else "tool", call=call if isinstance(call, str) else None,
                   limit=MAX_CALL)


def result_text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for part in content:
            if isinstance(part, str):
                parts.append(part)
            elif isinstance(part, dict) and isinstance(part.get("text"), str):
                parts.append(part["text"])
        return "\n".join(parts)
    if isinstance(content, dict):
        for key in ("content", "output", "text"):
            if isinstance(content.get(key), str):
                return content[key]
        return json.dumps(content, ensure_ascii=False, separators=(",", ":"))
    return ""


def tool_result(identity, content, call, time):
    return message(identity, "tool", "tool_result", result_text(content), time=time,
                   call=call if isinstance(call, str) else None, limit=MAX_RESULT)


def strip_wrappers(text):
    position = 0
    while match := WRAPPER.match(text, position):
        position = match.end()
    return text[position:].strip() if position else text


def claude_messages(record, start):
    kind = record.get("type")
    if kind not in ("user", "assistant") or record.get("isSidechain") or record.get("isMeta"):
        return []
    body = record.get("message")
    if not isinstance(body, dict):
        return []
    content, time = body.get("content"), record.get("timestamp")
    base = record.get("uuid") if isinstance(record.get("uuid"), str) and record["uuid"] else f"o{start}"
    if isinstance(content, str):
        content = [{"type": "text", "text": content}]
    if not isinstance(content, list):
        return []
    found = []
    for index, block in enumerate(content):
        if not isinstance(block, dict):
            continue
        identity, block_type = f"{base}:{index}", block.get("type")
        if block_type == "text" and isinstance(block.get("text"), str):
            text = block["text"]
            if kind == "user":
                if text.lstrip().startswith("<task-notification>"):
                    found.append(message(identity, "notice", "notice", "A background task finished", time=time))
                    continue
                text = strip_wrappers(text)
            if text.strip():
                found.append(message(identity, kind, "text", text, time=time))
        elif block_type == "thinking" and isinstance(block.get("thinking"), str) and block["thinking"].strip():
            found.append(message(identity, "assistant", "thinking", block["thinking"], time=time))
        elif block_type == "tool_use":
            found.append(tool_call(identity, block.get("name"), block.get("input"), block.get("id"), time))
        elif block_type == "tool_result":
            found.append(tool_result(identity, block.get("content"), block.get("tool_use_id"), time))
    return found


def codex_messages(record, start):
    time = record.get("timestamp")
    if record.get("type") == "compacted":
        return [message(f"o{start}:0", "notice", "notice", "The conversation was compacted", time=time)]
    payload = record.get("payload")
    if record.get("type") != "response_item" or not isinstance(payload, dict):
        return []
    base = payload.get("id") if isinstance(payload.get("id"), str) and payload["id"] else f"o{start}"
    kind, call = payload.get("type"), payload.get("call_id")
    if kind == "message":
        role, parts = payload.get("role"), payload.get("content")
        if role not in ("user", "assistant") or not isinstance(parts, list):
            return []
        found = []
        for index, part in enumerate(parts):
            text = part.get("text") if isinstance(part, dict) else None
            if not isinstance(text, str) or not text.strip():
                continue
            if role == "user" and CODEX_CONTEXT.match(text):
                continue
            found.append(message(f"{base}:{index}", role, "text", text, time=time))
        return found
    if kind == "agent_message" and isinstance(payload.get("message"), str) and payload["message"].strip():
        return [message(f"{base}:0", "assistant", "text", payload["message"], time=time)]
    if kind == "function_call":
        return [tool_call(f"{base}:0", payload.get("name"), payload.get("arguments"), call, time)]
    if kind == "custom_tool_call":
        return [tool_call(f"{base}:0", payload.get("name"), payload.get("input"), call, time)]
    if kind in ("function_call_output", "custom_tool_call_output"):
        return [tool_result(f"{base}:0", payload.get("output"), call, time)]
    if kind == "reasoning":
        summary = payload.get("summary")
        texts = [part["text"] for part in summary if isinstance(part, dict) and isinstance(part.get("text"), str)
                 and part["text"].strip()] if isinstance(summary, list) else []
        return [message(f"{base}:0", "assistant", "thinking", "\n\n".join(texts), time=time)] if texts else []
    return []


def normalise(agent, body, start):
    """Messages of one line, in order. `body` is None for an oversized line."""
    if body is None:
        return [message(f"o{start}:0", "notice", "notice", LARGE_RECORD)]
    try:
        record = json.loads(body)
    except (ValueError, RecursionError):
        return []
    if not isinstance(record, dict):
        return []
    try:
        return (claude_messages if agent == "claude" else codex_messages)(record, start)
    except (AttributeError, TypeError, KeyError):
        return []


def read_page(path, agent, *, before=None, after=None, limit=DEFAULT_LIMIT, stats=None):
    """One page of messages, oldest first: {"agent", "messages", "start", "end", "more"}.

    `before` pages backwards from that line start (end of file by default). `after` reads the complete
    lines from that offset onwards. Raises BadOffset for an offset that is not a line start.
    """
    if agent not in AGENTS or (before is not None and after is not None):
        raise BadOffset("Invalid conversation request.")
    limit = max(1, min(limit, MAX_LIMIT))
    with open(path, "rb") as raw:
        reader = _Counting(raw)
        size = reader.size()
        anchor = after if after is not None else before
        if anchor is not None:
            if anchor > size or (anchor > 0 and reader.byte_at(anchor - 1) != b"\n"):
                raise BadOffset("The conversation changed. Reload it.")
        if after is not None:
            return _forward(reader, agent, after, size, limit, stats)
        top = size if before is None else before
        if before is None:
            top = reader.last_newline_end(size)
        return _backward(reader, agent, top, limit, stats)


def _backward(reader, agent, top, limit, stats):
    pages, count, start = [], 0, top
    budget = CODEX_MAX_SCAN if agent == "codex" else MAX_SCAN
    for line_start, body, _ in lines_backward(reader, top):
        found = normalise(agent, body, line_start)
        pages.append(found)
        count += len(found)
        start = line_start
        if count >= limit or top - line_start >= budget:
            break
    if stats is not None:
        stats["bytes_read"] = reader.bytes_read
    messages = [item for found in reversed(pages) for item in found]
    return {"agent": agent, "messages": messages, "start": start, "end": top, "more": start > 0}


def _forward(reader, agent, after, size, limit, stats):
    messages, end = [], after
    budget = CODEX_MAX_SCAN if agent == "codex" else MAX_SCAN
    for _, body, line_end in lines_forward(reader, after):
        found = normalise(agent, body, end)
        messages.extend(found)
        end = line_end
        if len(messages) >= limit or end - after >= budget:
            break
    if stats is not None:
        stats["bytes_read"] = reader.bytes_read
    return {"agent": agent, "messages": messages, "start": after, "end": end, "more": after > 0, "more_after": after < end < size}


class _Counting:
    """A file reader that counts the bytes it hands out."""

    def __init__(self, raw):
        self.raw, self.bytes_read = raw, 0

    def seek(self, position):
        self.raw.seek(position)

    def read(self, size):
        data = self.raw.read(size)
        self.bytes_read += len(data)
        return data

    def size(self):
        return self.raw.seek(0, 2)

    def byte_at(self, position):
        self.raw.seek(position)
        return self.raw.read(1)

    def last_newline_end(self, size):
        """Offset just after the last newline: a partial last line, which may be mid-write, is left out."""
        position = size
        while position > 0:
            step = min(CHUNK, position)
            position -= step
            self.raw.seek(position)
            index = self.raw.read(step).rfind(b"\n")
            if index >= 0:
                return position + index + 1
        return 0
