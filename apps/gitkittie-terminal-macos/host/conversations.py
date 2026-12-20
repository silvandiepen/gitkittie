"""Read the Claude Code or Codex conversation behind a tmux session, one bounded page at a time.

Conversation files can be hundreds of megabytes and a single record can be megabytes, so nothing here
reads a whole file: pages are read backwards from a byte offset (or forwards for new records) and only
complete lines are used.
"""
from __future__ import annotations

import json
import os
import shutil
import tempfile
import time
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
# A page request may wait this long for the file to grow, checking every WAIT_STEP seconds.
MAX_WAIT = 25
WAIT_STEP = 0.4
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


def claude_process(pane_pid, terminal):
    """Process id and start time of the Claude process on this pane's terminal, or None."""
    try:
        pane = psutil.Process(pane_pid)
        for process in [pane, *pane.children(recursive=True)]:
            if agent_on_terminal(process_details(process.pid), "claude", terminal):
                return process.pid, process.create_time()
    except psutil.Error:
        return None
    return None


def locate_claude_by_process(home, pid, started):
    """Claude Code keeps a small file per running process that names its conversation and folder.

    That ties a pane to its own conversation when several sessions run in one folder.
    """
    for account in agent_launch.account_folders(agent_launch.AGENTS["claude"], home):
        record = agent_launch.read_object(account / "sessions" / f"{pid}.json")
        identity, folder, began = record.get("sessionId"), record.get("cwd"), record.get("startedAt")
        if (record.get("pid") != pid or not isinstance(identity, str) or not agent_launch.CLAUDE_SESSION.fullmatch(identity)
                or not isinstance(folder, str) or type(began) is not int):
            continue
        # A process id is reused over time. The file must belong to this process.
        if abs(began / 1000 - started) > 120:
            continue
        path = accept(account / "projects" / project_slug(folder) / f"{identity}.jsonl", "claude", home)
        if path is not None:
            return path
    return None


def claude_busy(home, pid, started):
    """Whether Claude Code's own per-process file says this process is in the middle of a turn."""
    for account in agent_launch.account_folders(agent_launch.AGENTS["claude"], home):
        record = agent_launch.read_object(account / "sessions" / f"{pid}.json")
        began = record.get("startedAt")
        if record.get("pid") == pid and type(began) is int and abs(began / 1000 - started) <= 120:
            return record.get("status") == "busy"
    return False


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


def claude_identity(path, home):
    """The session id and account folder name of a located Claude conversation file, or None."""
    try:
        resolved = Path(path).resolve(strict=True)
        if (accept(resolved, "claude", home) is None or resolved.parents[1].name != "projects"
                or not agent_launch.CLAUDE_SESSION.fullmatch(resolved.stem)):
            return None
        for folder in agent_launch.account_folders(agent_launch.AGENTS["claude"], home):
            if folder.resolve() == resolved.parents[2]:
                return resolved.stem, folder.name
    except (OSError, RuntimeError, ValueError, IndexError):
        return None
    return None


def claude_file(home, session_id, account, folder):
    """The conversation file Claude would resume from this folder, or None when it is gone."""
    if (not agent_launch.CLAUDE_SESSION.fullmatch(session_id or "") or account not in
            {item.name for item in agent_launch.account_folders(agent_launch.AGENTS["claude"], home)}):
        return None
    return accept(home / account / "projects" / project_slug(folder) / f"{session_id}.jsonl", "claude", home)


class CopyRefused(Exception):
    pass


def replace_if_newer(source, target, folder):
    """Copy `source` to `target` through a temporary file in `folder` and an atomic rename, unless the target is
    already at least as large and as new. Returns True when the file was written."""
    if target.exists():
        before, after = source.stat(), target.stat()
        if not (before.st_size > after.st_size or before.st_mtime > after.st_mtime):
            return False
    handle, temporary = tempfile.mkstemp(dir=folder, prefix=".copy-", suffix=".tmp")
    try:
        with os.fdopen(handle, "wb") as writer, open(source, "rb") as reader:
            shutil.copyfileobj(reader, writer)
        os.chmod(temporary, 0o600)
        os.replace(temporary, target)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise
    return True


def copy_claude_conversation(home, source, account):
    """Copy one located Claude conversation file into another account's folder for the same project.

    Only that one file moves. It is replaced in the target only when the source is larger or newer, through a
    temporary file in the same folder and an atomic rename. Symlinks are refused at both ends. Returns the target path.
    """
    resolved = accept(source, "claude", home)
    identity = claude_identity(resolved, home) if resolved else None
    if identity is None:
        raise CopyRefused("The conversation file could not be verified.")
    _, current = identity
    folders = {item.name: item for item in agent_launch.account_folders(agent_launch.AGENTS["claude"], home)}
    if account not in folders or account == current:
        raise CopyRefused("That account is unavailable.")
    try:
        projects = folders[account] / "projects"
        folder = projects / resolved.parent.name
        for existing in (folders[account], projects, folder):
            if existing.is_symlink():
                raise CopyRefused("The target account has a linked conversation folder.")
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        target = folder / resolved.name
        if target.is_symlink():
            raise CopyRefused("The target conversation file is a link.")
        replace_if_newer(resolved, target, folder)
    except OSError as error:
        raise CopyRefused("The conversation could not be copied to that account.") from error
    if accept(target, "claude", home) is None:
        raise CopyRefused("The conversation could not be verified in that account.")
    return target


CODEX_ROLLOUT = re.compile(r"rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-[0-9a-fA-F-]{36}\.jsonl")


def copy_codex_conversation(home, source, account):
    """Copy one located Codex rollout into another account's `sessions/<year>/<month>/<day>/` folder.

    The dated folder stays the one the conversation was started in, which is where `codex resume` looks. The file is
    replaced only when the source is larger or newer; links are refused at both ends. Returns the target path.
    """
    resolved = accept(source, "codex", home)
    if resolved is None or not CODEX_ROLLOUT.fullmatch(resolved.name):
        raise CopyRefused("The conversation file could not be verified.")
    folders = {item.name: item for item in agent_launch.account_folders(agent_launch.AGENTS["codex"], home)}
    try:
        current = next((name for name, folder in folders.items() if folder.resolve() == resolved.parents[4]), None)
        dated = [resolved.parents[index].name for index in (2, 1, 0)]
    except IndexError:
        current = None
    if current is None or account not in folders or account == current or resolved.parents[3].name != "sessions" \
            or not all(part.isdigit() for part in dated):
        raise CopyRefused("That account is unavailable.")
    try:
        base = folders[account]
        folder = base / "sessions" / Path(*dated)
        for existing in (base, *(base / "sessions" / Path(*dated[:count]) for count in range(0, 4))):
            if existing.is_symlink():
                raise CopyRefused("The target account has a linked conversation folder.")
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        target = folder / resolved.name
        if target.is_symlink():
            raise CopyRefused("The target conversation file is a link.")
        replace_if_newer(resolved, target, folder)
    except OSError as error:
        raise CopyRefused("The conversation could not be copied to that account.") from error
    if accept(target, "codex", home) is None:
        raise CopyRefused("The conversation could not be verified in that account.")
    return target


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


def report_thread(report):
    """The Codex conversation id a pane's hook report names, or None."""
    if not isinstance(report, str) or not report.startswith("{"):
        return None
    try:
        body = json.loads(report)
    except (ValueError, RecursionError):
        return None
    if isinstance(body, dict) and body.get("agent") == "codex" and isinstance(body.get("session"), str):
        return body["session"]
    return None


def locate_transcript(agent, home, report, thread, pane_pid, terminal, folder):
    """The transcript of the agent running in a pane, found the best way the pane allows.

    Claude: the hook report names it; without hooks, Claude Code's per-process file, then the newest file in the
    folder's project started after the process. Codex: the conversation id, from tmux or the hook report; without
    one, the rollout named after the moment the process started.
    """
    pane_pid = str(pane_pid or "")
    if agent == "claude":
        process = claude_process(int(pane_pid), terminal) if pane_pid.isdecimal() else None
        if process is not None and transcript_from_report(report) is None:
            found = locate_claude_by_process(home, *process)
            if found is not None:
                return found
        return locate_claude(home, report, folder, process[1] if process else None)
    if agent != "codex":
        return None
    located = locate_codex(home, thread or report_thread(report))
    if located is None and pane_pid.isdecimal():
        launch = codex_launch(int(pane_pid), terminal)
        if launch is not None:
            located = locate_codex_by_start(home, *launch)
    return located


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


def message(identity, role, kind, text, *, time=None, name=None, call=None, limit=MAX_TEXT, error=False):
    text, truncated = cut(text, limit)
    result = {"id": identity, "role": role, "kind": kind, "text": text}
    if error:
        result["error"] = True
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


EXIT_CODE = re.compile(r"^\s*(?:Process exited with code|Exit code:?)\s+(-?\d+)", re.IGNORECASE)


def tool_result(identity, content, call, time, *, failed=False):
    """A tool result. `error` is set when the agent flagged it, or when it reports a non-zero exit code."""
    text = result_text(content)
    match = EXIT_CODE.match(text)
    return message(identity, "tool", "tool_result", text, time=time,
                   call=call if isinstance(call, str) else None, limit=MAX_RESULT,
                   error=failed or (match is not None and int(match[1]) != 0))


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
            found.append(tool_result(identity, block.get("content"), block.get("tool_use_id"), time,
                                         failed=block.get("is_error") is True))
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


# What the agent is doing right now

LIVE_SCAN = 1024 * 1024
LIVE_RECORDS = 400
LIVE_INPUT = 600
INTERRUPTED = "[Request interrupted by user"


def live_call(name, arguments, call, stamp):
    text, _ = cut(compact(arguments, LIVE_INPUT), LIVE_INPUT)
    entry = {"call": call[:200] if isinstance(call, str) else "", "name": (name if isinstance(name, str) else "tool")[:120],
             "input": text}
    if isinstance(stamp, str) and 0 < len(stamp) <= 40:
        entry["time"] = stamp
    return entry


def claude_live(records):
    """(turn_open, open_calls) from Claude Code records, newest first.

    A turn is open until an assistant record ends it (`end_turn`), a `turn_duration` record follows it, or the
    reader interrupted it. A tool call is open while no `tool_result` for its id follows it in the same turn.
    """
    answered, calls, turn_open = set(), [], None
    for record in records:
        kind = record.get("type")
        if record.get("isSidechain"):
            continue
        if kind == "system":
            if record.get("subtype") == "turn_duration":
                if turn_open is None:
                    turn_open = False
                break
            continue
        body = record.get("message")
        content = body.get("content") if isinstance(body, dict) else None
        blocks = content if isinstance(content, list) else ([{"type": "text", "text": content}] if isinstance(content, str) else [])
        if kind == "assistant":
            if turn_open is None:
                turn_open = body.get("stop_reason") not in ("end_turn", "stop_sequence", "max_tokens", "refusal")
                if not turn_open:
                    break
            for block in reversed(blocks):
                if isinstance(block, dict) and block.get("type") == "tool_use" and block.get("id") not in answered:
                    calls.append(live_call(block.get("name"), block.get("input"), block.get("id"), record.get("timestamp")))
        elif kind == "user":
            texts = [block for block in blocks if isinstance(block, dict) and block.get("type") == "text"]
            for block in blocks:
                if isinstance(block, dict) and block.get("type") == "tool_result" and isinstance(block.get("tool_use_id"), str):
                    answered.add(block["tool_use_id"])
            if texts and not record.get("isMeta"):
                if turn_open is None:
                    turn_open = not str(texts[0].get("text", "")).lstrip().startswith(INTERRUPTED)
                break
            if turn_open is None and any(isinstance(b, dict) and b.get("type") == "tool_result" for b in blocks):
                turn_open = True
    return bool(turn_open), [call for call in reversed(calls) if call["call"] not in answered]


def codex_live(records):
    """(turn_open, open_calls) from Codex rollout records, newest first."""
    answered, calls, turn_open = set(), [], None
    for record in records:
        payload = record.get("payload")
        if not isinstance(payload, dict):
            continue
        kind = payload.get("type")
        if record.get("type") == "event_msg":
            if kind in ("task_complete", "turn_aborted"):
                if turn_open is None:
                    turn_open = False
                break
            if kind == "task_started":
                if turn_open is None:
                    turn_open = True
                break
        elif record.get("type") == "response_item":
            call = payload.get("call_id")
            if kind in ("function_call_output", "custom_tool_call_output") and isinstance(call, str):
                answered.add(call)
            elif kind in ("function_call", "custom_tool_call", "local_shell_call") and isinstance(call, str) and call not in answered:
                arguments = payload.get("arguments") if kind == "function_call" else (
                    payload.get("input") if kind == "custom_tool_call" else payload.get("action"))
                calls.append(live_call(payload.get("name") or "shell", arguments, call, record.get("timestamp")))
            if turn_open is None:
                turn_open = True
    return bool(turn_open), list(reversed(calls))


def read_live(path, agent):
    """What the agent is doing now: {"turn_open", "calls": [open tool calls, oldest first], "age": seconds since the
    file changed}. Reads at most the last megabyte, newest records first."""
    if agent not in AGENTS:
        return None
    with open(path, "rb") as raw:
        reader = _Counting(raw)
        size = reader.size()
        top = reader.last_newline_end(size)
        records = []
        for start, body, _ in lines_backward(reader, top):
            if len(records) >= LIVE_RECORDS or top - start >= LIVE_SCAN:
                break
            if body is None:
                continue
            try:
                record = json.loads(body)
            except (ValueError, RecursionError):
                continue
            if isinstance(record, dict):
                records.append(record)
        modified = os.fstat(raw.fileno()).st_mtime
    try:
        turn_open, calls = (claude_live if agent == "claude" else codex_live)(iter(records))
    except (AttributeError, TypeError, KeyError):
        return None
    return {"turn_open": turn_open, "calls": calls if turn_open else [], "age": max(0, int(time.time() - modified))}


def has_lines_after(path, offset):
    """True when the file holds a complete line after `offset` (a half-written last line does not count)."""
    with open(path, "rb") as raw:
        reader = _Counting(raw)
        size = reader.size()
        return size > offset and reader.last_newline_end(size) > offset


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
