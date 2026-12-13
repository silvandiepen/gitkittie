"""Report and perform the one-time setup that lets an agent account publish activity and read the global instructions."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from aiohttp import web

import agent_launch
import report_codex_activity

CACHE_SECONDS = 30
ACTIONS = ("hooks", "instructions")
HOOK_MARKERS = ("agent-activity", "report_codex_activity")
INSTRUCTIONS_ENTRY = "AGENTS.md"
BLOCK_START = "<!-- gitkittie-terminal:global-instructions -->"
BLOCK_END = "<!-- /gitkittie-terminal:global-instructions -->"
LARGEST_FILE = 4 * 1024 * 1024
GIT_TIMEOUT = 2


def default_instructions(home):
    return home / "Projects" / "Agents"


def abbreviate(path, home):
    try:
        return "~/" + path.relative_to(home).as_posix()
    except ValueError:
        return str(path)


def has_our_command(groups):
    if not isinstance(groups, list):
        return False
    for group in groups:
        hooks = group.get("hooks") if isinstance(group, dict) else None
        for hook in hooks if isinstance(hooks, list) else ():
            command = hook.get("command") if isinstance(hook, dict) else None
            if isinstance(command, str) and any(marker in command for marker in HOOK_MARKERS):
                return True
    return False


def hooks_installed(tool, folder, home):
    """True when every Claude hook event reports to Terminal; None for agents without a hook installer."""
    if tool != "claude":
        return None
    # The default account's settings live in home/.claude, which is its folder.
    hooks = agent_launch.read_object(folder / "settings.json").get("hooks")
    if not isinstance(hooks, dict):
        return False
    return all(has_our_command(hooks.get(event)) for event in report_codex_activity.AGENT_EVENTS["claude"])


def user_files(tool, folder, home):
    """The account's user-level instruction files that count as linked, most specific first."""
    if tool == "claude":
        return [folder / "CLAUDE.md", home / ".claude" / "CLAUDE.md"]
    return [folder / "AGENTS.md"]


def read_text(path):
    try:
        if path.stat().st_size > LARGEST_FILE:
            return ""
        return path.read_text(errors="replace")
    except OSError:
        return ""


def instructions_linked(tool, folder, home, instructions):
    """None without a global instructions entry file, else whether the account's own file mentions the folder."""
    if not (instructions / INSTRUCTIONS_ENTRY).is_file():
        return None
    spellings = {str(instructions), abbreviate(instructions, home)}
    return any(spelling in read_text(path) for path in user_files(tool, folder, home) for spelling in spellings)


def git_output(instructions, *arguments):
    git = shutil.which("git") or "/usr/bin/git"
    try:
        result = subprocess.run([git, "-C", str(instructions), *arguments], capture_output=True, text=True,
                                timeout=GIT_TIMEOUT, stdin=subprocess.DEVNULL, check=True)
    except (OSError, subprocess.SubprocessError):
        return None
    return result.stdout.strip() or None


def instructions_info(instructions, home):
    if not (instructions / INSTRUCTIONS_ENTRY).is_file():
        return None
    revision = git_output(instructions, "rev-parse", "--short", "HEAD")
    stamp = git_output(instructions, "log", "-1", "--format=%ct")
    return {"path": abbreviate(instructions, home), "revision": revision,
            "committed_at": int(stamp) if stamp and stamp.isdecimal() else None}


def account_entries(tool, home):
    return {folder.name: folder for folder in agent_launch.account_folders(agent_launch.AGENTS[tool], home)}


def annotate(agents, home, instructions):
    result = []
    for agent in agents:
        folders = account_entries(agent["id"], home)
        accounts = []
        for account in agent["accounts"]:
            folder = folders.get(account["id"])
            accounts.append({**account,
                             "hooks": hooks_installed(agent["id"], folder, home) if folder else None,
                             "instructions": instructions_linked(agent["id"], folder, home, instructions) if folder else None})
        result.append({**agent, "accounts": accounts})
    return result


def host_entry_point():
    """The command words that run this host's own activity reporter."""
    if getattr(sys, "_MEIPASS", None):
        return [sys.executable, "agent-activity"]
    return [sys.executable, str(Path(report_codex_activity.__file__).resolve())]


def refuse_link(path):
    if path.is_symlink():
        raise web.HTTPConflict(text=f"{path.name} is a link. Edit its target by hand.")


def merge_hooks(settings, tmux, entry_point=None):
    """Return settings with the Claude hook set added, or None when it is complete already."""
    wanted = report_codex_activity.hook_settings("claude", entry_point or host_entry_point(), tmux)["hooks"]
    hooks = settings.get("hooks", {})
    if not isinstance(hooks, dict) or any(not isinstance(groups, list) for groups in hooks.values()):
        raise web.HTTPConflict(text="The hooks in settings.json have an unexpected shape. Edit them by hand.")
    changed = False
    merged = {**hooks}
    for event, groups in wanted.items():
        if not has_our_command(merged.get(event)):
            merged[event] = [*merged.get(event, []), *groups]
            changed = True
    return {**settings, "hooks": merged} if changed else None


def install_hooks(folder, tmux, entry_point=None):
    path = folder / "settings.json"
    refuse_link(path)
    settings, mode = {}, 0o600
    if path.exists():
        try:
            if path.stat().st_size > LARGEST_FILE:
                raise ValueError("too large")
            settings = json.loads(path.read_text())
            mode = path.stat().st_mode & 0o7777
        except (OSError, ValueError):
            settings = None
        if not isinstance(settings, dict):
            raise web.HTTPConflict(text="settings.json is not a JSON object. Fix or remove it first.")
    merged = merge_hooks(settings, tmux, entry_point)
    if merged is None:
        return
    descriptor, name = tempfile.mkstemp(prefix=".settings.", suffix=".tmp", dir=folder)
    try:
        with os.fdopen(descriptor, "w") as temporary:
            json.dump(merged, temporary, indent=2, ensure_ascii=False)
            temporary.write("\n")
        os.chmod(name, mode)
        os.replace(name, path)
    except BaseException:
        Path(name).unlink(missing_ok=True)
        raise


def instructions_block(instructions, home):
    path = abbreviate(instructions, home)
    return (f"{BLOCK_START}\n## Global instructions\n"
            f"Read `{path}/{INSTRUCTIONS_ENTRY}` first and follow it; it lists the companion files to read for the work at hand. "
            f"When asked to change these instructions, edit the files in `{path}` and follow that folder's own rules about committing.\n"
            f"{BLOCK_END}\n")


def install_instructions(tool, folder, home, instructions):
    if not (instructions / INSTRUCTIONS_ENTRY).is_file():
        raise web.HTTPConflict(text="The global instructions folder was not found on this host.")
    path = user_files(tool, folder, home)[0]
    refuse_link(path)
    try:
        existing = path.read_bytes() if path.exists() else b""
    except OSError:
        raise web.HTTPConflict(text=f"{path.name} could not be read.")
    if BLOCK_START.encode() in existing:
        return
    separator = b"" if not existing else b"\n" * (2 - min(2, len(existing) - len(existing.rstrip(b"\n"))))
    block = separator + instructions_block(instructions, home).encode()
    # Append only: whatever the file holds stays byte for byte.
    descriptor = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o644)
    with os.fdopen(descriptor, "ab") as handle:
        handle.write(block)


class AgentSetup:
    def __init__(self, instructions=None):
        self.override = instructions
        self.lock = threading.Lock()
        self.cached = None

    def folder(self, home):
        return self.override or default_instructions(home)

    def snapshot(self, search_path, home):
        """The agent options with their setup state, and the global instructions revision. Cached briefly."""
        with self.lock:
            key = (search_path, str(home), str(self.folder(home)))
            if self.cached and self.cached[0] == key and time.monotonic() - self.cached[1] < CACHE_SECONDS:
                return self.cached[2]
            instructions = self.folder(home)
            result = (annotate(agent_launch.options(search_path, home), home, instructions),
                      instructions_info(instructions, home))
            self.cached = (key, time.monotonic(), result)
            return result

    def invalidate(self):
        with self.lock:
            self.cached = None

    def apply(self, tool, account, action, search_path, home, tmux):
        if tool not in agent_launch.AGENTS or not isinstance(account, str) or account not in {
                item["id"] for item in agent_launch.accounts(tool, home)}:
            raise web.HTTPBadRequest(text="That account is unavailable on this host.")
        if action not in ACTIONS:
            raise web.HTTPBadRequest(text="Choose hooks or instructions.")
        if action == "hooks" and tool != "claude":
            raise web.HTTPBadRequest(text="Hooks for this agent are not supported yet.")
        folder = home / account
        try:
            with self.lock:
                if action == "hooks":
                    if not Path(tmux).is_absolute():
                        tmux = shutil.which(tmux, path=search_path) or tmux
                    install_hooks(folder, tmux)
                else:
                    install_instructions(tool, folder, home, self.folder(home))
        except OSError as error:
            raise web.HTTPConflict(text=f"Could not update {folder.name}: {error.strerror or type(error).__name__}.")
        self.invalidate()
        return self.snapshot(search_path, home)
