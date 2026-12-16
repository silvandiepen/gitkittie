"""Publish supported agent lifecycle metadata to the calling tmux pane."""
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path
from typing import NamedTuple

OPTION = "@gitkittie_agent_state"
LAUNCH_PID = "GITKITTIE_CODEX_LAUNCH_PID"
LAUNCH_STARTED = "GITKITTIE_CODEX_LAUNCH_STARTED"
COMMON_EVENTS = ("SessionStart", "UserPromptSubmit", "SubagentStart", "SubagentStop", "Stop", "SessionEnd")
AGENT_EVENTS = {"codex": (*COMMON_EVENTS, "Interrupt"),
                "claude": (*COMMON_EVENTS, "StopFailure", "PreToolUse", "PostToolUse", "PermissionRequest")}
# Events whose absence means activity reporting is off. PermissionRequest only adds the exact command to a request
# the host already reads from the screen, so a setup made before it existed still counts as on.
OPTIONAL_EVENTS = {"claude": ("PermissionRequest",)}
# Only calls to the Agent tool start subagents, so Claude's tool events are limited to it.
HOOK_MATCHERS = {"claude": {"PreToolUse": "Agent", "PostToolUse": "Agent"}}
AGENT_ID = re.compile(r"[A-Za-z0-9_-]{1,80}")
# Keep in step with agent_launch.MODEL (a hook must not import the host's web dependencies).
MODEL_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/\[\]-]{0,63}")
LARGEST_STATE = 8000
MAX_PENDING = 16
CALL_FIELDS = ("task", "model", "parent", "call")
PROCESS_COMMANDS = {"codex": {"codex", "codex.exe"}, "claude": {"claude", "claude-code"}}


class ProcessDetails(NamedTuple):
    parent: int
    started: str
    terminal: str | int
    foreground: bool
    command: str


def process_details(pid):
    try:
        if sys.platform.startswith("linux"):
            # comm can contain spaces and parentheses. Parse the rest from its closing delimiter.
            path = Path(f"/proc/{pid}/stat")
            name, fields = path.read_text(errors="replace").rsplit(") ", 1)
            fields = fields.split()
            command = name.split(" (", 1)[1]
            return ProcessDetails(int(fields[1]), fields[19], int(fields[4]),
                                  fields[0] != "Z" and fields[2] == fields[5], command)
        result = subprocess.run(
            ["/bin/ps", "-o", "ppid=", "-o", "lstart=", "-o", "tty=", "-o", "pgid=", "-o", "tpgid=", "-o", "state=",
             "-o", "comm=", "-p", str(pid)], check=True, capture_output=True, text=True, timeout=0.3,
            env={**os.environ, "LC_ALL": "C", "TZ": "UTC"})
        parent, day, month, date, clock, year, terminal, group, foreground, state, command = result.stdout.split(maxsplit=10)
        started = " ".join((day, month, date, clock, year))
        return ProcessDetails(int(parent), started, terminal,
                              "Z" not in state and group == foreground, Path(command.strip()).name)
    except (OSError, ValueError, IndexError, subprocess.SubprocessError):
        return None


def process_details_many(pids):
    """`process_details` for several processes with one `ps` instead of one per process. Missing ones are absent."""
    pids = list(dict.fromkeys(pids))
    if not pids:
        return {}
    if sys.platform.startswith("linux"):
        return {pid: details for pid in pids if (details := process_details(pid))}
    try:
        result = subprocess.run(
            ["/bin/ps", "-o", "pid=", "-o", "ppid=", "-o", "lstart=", "-o", "tty=", "-o", "pgid=", "-o", "tpgid=",
             "-o", "state=", "-o", "comm=", "-p", ",".join(map(str, pids))],
            capture_output=True, text=True, timeout=1.5, env={**os.environ, "LC_ALL": "C", "TZ": "UTC"})
    except (OSError, subprocess.SubprocessError):
        return {}
    found = {}
    for line in result.stdout.splitlines():
        try:
            pid, parent, day, month, date, clock, year, terminal, group, foreground, state, command = line.split(maxsplit=11)
            found[int(pid)] = ProcessDetails(int(parent), " ".join((day, month, date, clock, year)), terminal,
                                             "Z" not in state and group == foreground, Path(command.strip()).name)
        except ValueError:
            continue
    return found


def agent_on_terminal(details, agent, terminal):
    if not details or details.command not in PROCESS_COMMANDS[agent] or not terminal.startswith("/dev/"):
        return False
    if isinstance(details.terminal, str):
        return details.terminal == terminal.removeprefix("/dev/")
    try:
        return details.terminal == os.stat(terminal).st_rdev
    except OSError:
        return False


def hook_process(agent, terminal):
    if agent == "codex" and LAUNCH_PID in os.environ:
        return launched_codex_process(terminal)
    pid = os.getppid()
    for _ in range(8):
        if pid <= 1:
            break
        details = process_details(pid)
        if details is None:
            break
        if agent_on_terminal(details, agent, terminal):
            return {"pid": pid, "started": details.started}
        pid = details.parent
    return None


def launched_codex_process(terminal):
    pid = os.environ.get(LAUNCH_PID, "")
    if not re.fullmatch(r"[1-9][0-9]{0,9}", pid) or not terminal.startswith("/dev/"):
        return None
    anchor_pid = int(pid)
    anchor = process_details(anchor_pid)
    if anchor is None or anchor.started != os.environ.get(LAUNCH_STARTED):
        return None
    if anchor.foreground and agent_on_terminal(anchor, "codex", terminal):
        return {"pid": anchor_pid, "started": anchor.started}

    # npm's Codex command can leave a Node wrapper above the native TUI.
    try:
        processes = subprocess.run(
            ["/bin/ps", "-t", terminal.removeprefix("/dev/"), "-o", "pid=", "-o", "ppid="],
            check=True, capture_output=True, text=True, timeout=0.3,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    matches = []
    for line in processes.stdout.splitlines():
        fields = line.split()
        if len(fields) != 2 or fields[1] != pid or not fields[0].isdecimal():
            continue
        child = int(fields[0])
        details = process_details(child)
        if details and details.parent == anchor_pid and details.foreground and agent_on_terminal(details, "codex", terminal):
            matches.append({"pid": child, "started": details.started})
    return matches[0] if len(matches) == 1 else None


def launch_codex(executable, arguments):
    pane = os.environ.get("TMUX_PANE", "")
    socket = os.environ.get("TMUX", "")
    if not re.fullmatch(r"%[0-9]+", pane) or not socket:
        raise SystemExit("Launch Codex from the tmux pane you want Terminal to monitor.")
    pid = os.getpid()
    details = process_details(pid)
    if details is None:
        raise SystemExit("Could not verify the Codex launcher process.")
    context = {"TMUX": socket, "TMUX_PANE": pane, LAUNCH_PID: str(pid), LAUNCH_STARTED: details.started}
    options = [option for key, value in context.items()
               for option in ("-c", f"shell_environment_policy.set.{key}={json.dumps(value, ensure_ascii=False)}")]
    os.execvp(executable, [executable, *options, *arguments])


def short_text(value):
    if not isinstance(value, str):
        return None
    text = " ".join(value.split())[:80].strip()
    return text if text and text.isprintable() else None


def call_data(task, model, parent, call):
    """Validate the optional facts about one Agent tool call. A failing value is left out."""
    data = {}
    if (text := short_text(task)) is not None:
        data["task"] = text
    if isinstance(model, str) and MODEL_NAME.fullmatch(model):
        data["model"] = model
    if isinstance(parent, str) and AGENT_ID.fullmatch(parent):
        data["parent"] = parent
    if isinstance(call, str) and AGENT_ID.fullmatch(call):
        data["call"] = call
    return data


def hook_approval(event):
    # Imported late: the validation lives with the rest of the approval code.
    import agent_approval
    return agent_approval.hook_request(event)


def pre_agent_call(current, event):
    tool_input = event.get("tool_input")
    tool_input = tool_input if isinstance(tool_input, dict) else {}
    call = event.get("tool_use_id")
    if not isinstance(call, str) or not AGENT_ID.fullmatch(call):
        return
    name = tool_input.get("subagent_type")
    name = name.strip()[:80] if isinstance(name, str) and name.strip() else "general-purpose"
    entry = {"name": name, **call_data(tool_input.get("description"), tool_input.get("model"),
                                       event.get("agent_id"), call)}
    pending = [item for item in current.get("pending", []) if isinstance(item, dict) and item.get("call") != call]
    current["pending"] = [*pending, entry][-MAX_PENDING:]


def post_agent_call(current, event):
    call, response = event.get("tool_use_id"), event.get("tool_response")
    response = response if isinstance(response, dict) else {}
    identity = response.get("agentId")
    if not isinstance(call, str) or not isinstance(identity, str) or not AGENT_ID.fullmatch(identity):
        return
    rows = current["subagents"]
    target = next((row for row in rows if isinstance(row, dict) and row.get("id") == identity), None)
    model = response.get("resolvedModel")
    pending = [item for item in current.get("pending", []) if isinstance(item, dict)]
    if target is None:
        # The tool result can arrive before the subagent's own start event. Keep it for that start.
        for item in pending:
            if item.get("call") == call:
                item["agent"] = identity
                if isinstance(model, str) and MODEL_NAME.fullmatch(model):
                    item["model"] = model
        return
    queued = next((item for item in pending if item.get("call") == call), None)
    holder = next((row for row in rows if row is not target and isinstance(row, dict) and row.get("call") == call), None)
    if target.get("call") == call:
        pass
    elif queued is not None:
        pending.remove(queued)
        if "call" in target:
            # The row had taken another call's data by arrival order: give it back to that call.
            pending.append({"name": target.get("name", "Subagent"), **{key: target[key] for key in CALL_FIELDS if key in target}})
        for key in CALL_FIELDS:
            target.pop(key, None)
        target.update({key: queued[key] for key in CALL_FIELDS if key in queued})
    elif holder is not None:
        for key in CALL_FIELDS:
            mine, theirs = target.pop(key, None), holder.pop(key, None)
            if theirs is not None:
                target[key] = theirs
            if mine is not None:
                holder[key] = mine
    current["pending"] = pending[-MAX_PENDING:]
    if isinstance(model, str) and MODEL_NAME.fullmatch(model):
        target["model"] = model
    if response.get("status") == "completed":
        target["state"] = "done"


def fit_state(current):
    def size():
        return len(json.dumps(current, ensure_ascii=False, separators=(",", ":")).encode("utf-8"))

    while size() > LARGEST_STATE and current["subagents"]:
        rows = current["subagents"]
        victim = next((index for index, row in enumerate(rows) if row.get("state") == "done"), 0)
        del rows[victim]
    while size() > LARGEST_STATE and current.get("pending"):
        del current["pending"][0]


def update(current, event, process=None, *, agent="codex"):
    session, kind = event.get("session_id"), event.get("hook_event_name")
    if not isinstance(session, str) or not session or len(session) > 160:
        return current
    if current and current.get("process") is not None and process is None:
        return current
    if kind == "SessionEnd":
        if (current and current.get("agent") == agent and current.get("session") == session
                and current.get("process") in (None, process)):
            return None
        return current
    if (not current or current.get("agent") != agent or current.get("session") != session
            or current.get("process") != process):
        current = {"session": session, "agent": agent, "state": "idle", "subagents": []}
    if process is not None:
        current["process"] = process
    current["timestamp"] = int(time.time())
    transcript = event.get("transcript_path")
    if agent == "claude" and isinstance(transcript, str) and transcript.startswith("/") and len(transcript) <= 1024:
        current["transcript"] = transcript
    # Claude Code names its permission mode in every hook. It is as old as the event, so the screen wins when both exist.
    mode = event.get("permission_mode")
    if agent == "claude" and isinstance(mode, str) and re.fullmatch(r"[A-Za-z]{1,24}", mode):
        current["permission_mode"] = mode
    if agent == "claude" and kind == "PermissionRequest":
        # What Claude Code is about to ask. Terminal uses it only while the same dialog is on the pane's screen.
        request = hook_approval(event)
        if request is None:
            current.pop("approval", None)
        else:
            current["approval"] = {**request, "timestamp": int(time.time())}
    elif kind in ("UserPromptSubmit", "Stop", "StopFailure", "Interrupt", "SessionStart"):
        current.pop("approval", None)
    if kind == "UserPromptSubmit":
        current["state"] = "running"
        prompt = event.get("prompt")
        # Claude Code delivers a background subagent's result as a prompt. That is not a new turn by the user.
        if agent == "claude" and not (isinstance(prompt, str) and prompt.lstrip().startswith("<task-notification>")):
            # A finished subagent stays visible until the next turn begins.
            current["subagents"] = [row for row in current["subagents"]
                                    if not isinstance(row, dict) or row.get("state") != "done"]
            current["pending"] = []
    elif kind == "Stop":
        current["state"] = "done"
    elif kind == "Interrupt":
        current["state"] = "idle"
    elif kind == "StopFailure":
        current["state"] = "needs-attention"
    elif agent == "claude" and kind in ("PreToolUse", "PostToolUse"):
        if event.get("tool_name") == "Agent":
            (pre_agent_call if kind == "PreToolUse" else post_agent_call)(current, event)
    elif kind in ("SubagentStart", "SubagentStop"):
        identity = event.get("agent_id")
        if not isinstance(identity, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,80}", identity):
            return current
        label = event.get("agent_type")
        if agent == "claude" and label == "":
            return current
        if not isinstance(label, str) or not label.isprintable() or not label.strip():
            label = "Subagent"
        rows = [row for row in current["subagents"] if isinstance(row, dict) and row.get("id") != identity]
        previous = next((row for row in current["subagents"] if isinstance(row, dict) and row.get("id") == identity), {})
        row = {"id": identity, "name": label.strip()[:80], "state": "running" if kind == "SubagentStart" else "done"}
        if agent == "claude":
            row.update({key: previous[key] for key in (*CALL_FIELDS, "started") if key in previous})
            row.setdefault("started", int(time.time()))
            if kind == "SubagentStart" and "call" not in row:
                pending = [item for item in current.get("pending", []) if isinstance(item, dict)]
                match = (next((item for item in pending if item.get("agent") == identity), None)
                         or next((item for item in pending if "agent" not in item and item.get("name") == row["name"]), None))
                if match is not None:
                    pending.remove(match)
                    row.update({key: match[key] for key in CALL_FIELDS if key in match})
                current["pending"] = pending
        rows.append(row)
        current["subagents"] = rows[-32:]
    if agent == "claude":
        fit_state(current)
    return current


def report(event, executable, *, agent="codex"):
    pane = os.environ.get("TMUX_PANE", "")
    if not re.fullmatch(r"%[0-9]+", pane):
        return

    def tmux(*args):
        return subprocess.run([executable, *args], check=True, capture_output=True, text=True, timeout=0.5).stdout

    lock = f"gitkittie-agent-{pane}"
    tmux("wait-for", "-L", lock)
    try:
        stored = tmux("show-options", "-pqv", "-t", pane, OPTION)
        try:
            current = json.loads(stored)
        except (ValueError, RecursionError):
            current = None
        if not isinstance(current, dict) or not isinstance(current.get("subagents"), list):
            current = None
        terminal = tmux("display-message", "-p", "-t", pane, "#{pane_tty}").strip()
        process = hook_process(agent, terminal)
        if agent == "codex" and LAUNCH_PID in os.environ and process is None:
            return
        response = update(current, event, process, agent=agent)
        if response is None:
            if current is not None:
                tmux("set-option", "-pu", "-t", pane, OPTION)
        else:
            tmux("set-option", "-p", "-t", pane, OPTION, json.dumps(response, ensure_ascii=False, separators=(",", ":")))
    finally:
        tmux("wait-for", "-U", lock)


def hook_settings(agent, entry_point, tmux):
    """The hooks setting that makes `agent` report its lifecycle to the pane."""
    command = shlex.join([*entry_point, "--tmux", tmux, "--agent", agent])
    hooks = {}
    for event in AGENT_EVENTS[agent]:
        group = {"hooks": [{"type": "command", "command": command, "timeout": 3}]}
        if event in HOOK_MATCHERS.get(agent, {}):
            group = {"matcher": HOOK_MATCHERS[agent][event], **group}
        hooks[event] = [group]
    return {"hooks": hooks}


def main(arguments=None, *, entry_point=None, tmux="tmux"):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tmux", default=tmux, help="tmux executable if it is outside PATH")
    parser.add_argument("--agent", choices=AGENT_EVENTS, default="codex", help="agent that sends lifecycle events")
    parser.add_argument("--print-hooks", action="store_true")
    parser.add_argument("--codex", default="codex", help="Codex executable for --launch-codex")
    parser.add_argument("--launch-codex", nargs=argparse.REMAINDER, help="launch Codex with this pane's activity context")
    args = parser.parse_args(arguments)
    if args.launch_codex is not None:
        launch_codex(args.codex, args.launch_codex)
        return
    events = AGENT_EVENTS[args.agent]
    if args.print_hooks:
        executable = entry_point or [sys.executable, str(Path(__file__).resolve())]
        print(json.dumps(hook_settings(args.agent, executable, args.tmux), indent=2))
        return
    body = json.load(sys.stdin)
    if isinstance(body, dict) and body.get("hook_event_name") in events:
        try:
            report(body, args.tmux, agent=args.agent)
        except (OSError, subprocess.SubprocessError) as error:
            print(f"Terminal activity could not be published: {type(error).__name__}", file=sys.stderr)
            sys.exit(1)
    print("{}")


if __name__ == "__main__":
    main()
