"""Record Claude Code's subscription limits for one account folder.

Claude Code passes `rate_limits` to its status line command on stdin (only for Pro, Max and Ultra plans, and only
after the first API response of a session). Agent Setup points an account's status line at `main` below, which
stores the numbers in the account folder for the host to read and then prints a status line. A status line the
account already had is kept in `statusline-original.json`, runs with the same input, and supplies the output.

This module must stay importable without the host's web dependencies: Claude Code starts it for every refresh.
"""
from __future__ import annotations

import argparse
import json
import os
import shlex
import subprocess
import sys
import tempfile
import time
from pathlib import Path

FOLDER_NAME = "gitkittie-terminal"
SNAPSHOT_NAME = "usage.json"
ORIGINAL_NAME = "statusline-original.json"
COMMAND_MARKERS = ("claude-statusline", "claude_usage")
WINDOWS = {"five_hour": 300, "seven_day": 10080}
LARGEST_INPUT = 4 * 1024 * 1024
LARGEST_SNAPSHOT = 64 * 1024
CHAIN_TIMEOUT = 5
PERIODS = ("daily", "weekly", "monthly")


def state_folder(folder):
    return folder / FOLDER_NAME


def statusline_command(entry_point, folder):
    """The shell command for settings.json that records the limits for `folder`."""
    return shlex.join([*entry_point, "--folder", str(folder)])


def is_ours(status_line):
    command = status_line.get("command") if isinstance(status_line, dict) else None
    return isinstance(command, str) and any(marker in command for marker in COMMAND_MARKERS)


def number(value, low=None, high=None):
    """A finite JSON number inside the range, else None. Booleans are not numbers."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value or abs(value) == float("inf"):
        return None
    if (low is not None and value < low) or (high is not None and value > high):
        return None
    return value


def parse_windows(rate_limits, now):
    """Validated windows from Claude Code's `rate_limits`, keyed by window name, each stamped with `now`."""
    found = {}
    if not isinstance(rate_limits, dict):
        return found
    for name in (*WINDOWS, "spend_limit"):
        window = rate_limits.get(name)
        if not isinstance(window, dict):
            continue
        used = number(window.get("used_percentage"), 0)
        resets = number(window.get("resets_at"), 1)
        if used is None or resets is None:
            continue
        entry = {"used_percentage": used, "resets_at": int(resets), "captured_at": now}
        if name == "spend_limit":
            for key in ("used_usd", "limit_usd"):
                value = number(window.get(key), 0)
                if value is not None:
                    entry[key] = value
            if window.get("period") in PERIODS:
                entry["period"] = window["period"]
        found[name] = entry
    return found


def merge_windows(old, new, now):
    """Combine the stored windows with a new reading.

    Several sessions of one account write the same file and an idle session can report numbers that are older than
    another session's. Within one window the used percentage only grows, so the larger value of the same window
    wins; a window that has not ended yet and is missing from the new reading is kept.
    """
    merged = {}
    for name in {*old, *new}:
        before, after = old.get(name), new.get(name)
        if after is None:
            if before["resets_at"] > now:
                merged[name] = before
            continue
        if before is None or after["resets_at"] > before["resets_at"]:
            merged[name] = after
        elif after["resets_at"] < before["resets_at"]:
            merged[name] = before
        else:
            merged[name] = {**after, "used_percentage": max(after["used_percentage"], before["used_percentage"])}
    return merged


def read_snapshot(folder):
    """The stored snapshot of an account folder, or None when there is none or it is unreadable."""
    path = state_folder(folder) / SNAPSHOT_NAME
    try:
        if path.stat().st_size > LARGEST_SNAPSHOT:
            return None
        value = json.loads(path.read_text())
    except (OSError, ValueError):
        return None
    if not isinstance(value, dict) or not isinstance(value.get("windows"), dict):
        return None
    windows = {}
    for name, window in value["windows"].items():
        if name not in (*WINDOWS, "spend_limit") or not isinstance(window, dict):
            continue
        used, resets, captured = (number(window.get(key), low) for key, low in
                                  (("used_percentage", 0), ("resets_at", 1), ("captured_at", 0)))
        if used is None or resets is None or captured is None:
            continue
        entry = {"used_percentage": used, "resets_at": int(resets), "captured_at": int(captured)}
        if name == "spend_limit":
            entry.update({key: window[key] for key in ("used_usd", "limit_usd") if number(window.get(key), 0) is not None})
            if window.get("period") in PERIODS:
                entry["period"] = window["period"]
        windows[name] = entry
    return {"captured_at": int(number(value.get("captured_at"), 0) or 0), "windows": windows}


def write_atomically(path, text, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    descriptor, name = tempfile.mkstemp(prefix=".usage.", suffix=".tmp", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w") as temporary:
            temporary.write(text)
        os.chmod(name, mode)
        os.replace(name, path)
    except BaseException:
        Path(name).unlink(missing_ok=True)
        raise


def record(folder, payload, now=None):
    """Store the limits from one status line payload. Returns True when something was written."""
    now = int(now if now is not None else time.time())
    new = parse_windows(payload.get("rate_limits") if isinstance(payload, dict) else None, now)
    if not new:
        return False
    previous = read_snapshot(folder)
    windows = merge_windows(previous["windows"] if previous else {}, new, now)
    session = payload.get("session_id")
    snapshot = {"version": 1, "captured_at": now,
                "session_id": session if isinstance(session, str) and len(session) <= 80 and session.isprintable() else None,
                "windows": windows}
    write_atomically(state_folder(folder) / SNAPSHOT_NAME, json.dumps(snapshot, indent=2) + "\n")
    return True


def original_status_line(folder):
    """The status line the account had before Terminal took it over, or None."""
    try:
        value = json.loads((state_folder(folder) / ORIGINAL_NAME).read_text())
    except (OSError, ValueError):
        return None
    return value if isinstance(value, dict) and isinstance(value.get("command"), str) else None


def default_line(payload):
    """What the status line shows when the account had none of its own."""
    parts = []
    model = payload.get("model") if isinstance(payload, dict) else None
    name = model.get("display_name") if isinstance(model, dict) else None
    if isinstance(name, str) and name.isprintable():
        parts.append(name)
    windows = parse_windows(payload.get("rate_limits") if isinstance(payload, dict) else None, 0)
    for key, label in (("five_hour", "5h"), ("seven_day", "7d")):
        if key in windows:
            parts.append(f"{label} {windows[key]['used_percentage']:.0f}%")
    return " · ".join(parts)


def main(arguments=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, required=True, help="Claude account folder this status line belongs to")
    args = parser.parse_args(arguments)
    raw = sys.stdin.buffer.read(LARGEST_INPUT + 1)
    if len(raw) > LARGEST_INPUT:
        print("Status line input was too large.", file=sys.stderr)
        sys.exit(1)
    try:
        payload = json.loads(raw)
    except ValueError:
        payload = None
    if isinstance(payload, dict):
        try:
            record(args.folder, payload)
        except OSError as error:
            print(f"Terminal could not store the usage limits: {type(error).__name__}", file=sys.stderr)
    original = original_status_line(args.folder)
    if original is None:
        print(default_line(payload))
        return
    try:
        result = subprocess.run(original["command"], shell=True, input=raw, capture_output=True,
                                timeout=CHAIN_TIMEOUT, check=False)
    except subprocess.TimeoutExpired:
        print("The previous status line did not answer in time.", file=sys.stderr)
        sys.exit(1)
    sys.stdout.buffer.write(result.stdout)
    sys.stdout.buffer.flush()
    sys.stderr.buffer.write(result.stderr)
    sys.exit(result.returncode)


if __name__ == "__main__":
    main()
