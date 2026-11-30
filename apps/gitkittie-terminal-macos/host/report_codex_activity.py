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
AGENT_EVENTS = {"codex": (*COMMON_EVENTS, "Interrupt"), "claude": (*COMMON_EVENTS, "StopFailure")}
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
    if kind == "UserPromptSubmit":
        current["state"] = "running"
    elif kind == "Stop":
        current["state"] = "done"
    elif kind == "Interrupt":
        current["state"] = "idle"
    elif kind == "StopFailure":
        current["state"] = "needs-attention"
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
        rows.append({"id": identity, "name": label.strip()[:80],
                     "state": "running" if kind == "SubagentStart" else "done"})
        current["subagents"] = rows[-32:]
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
        command = shlex.join([*executable, "--tmux", args.tmux, "--agent", args.agent])
        hooks = {event: [{"hooks": [{"type": "command", "command": command, "timeout": 3}]}] for event in events}
        print(json.dumps({"hooks": hooks}, indent=2))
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
