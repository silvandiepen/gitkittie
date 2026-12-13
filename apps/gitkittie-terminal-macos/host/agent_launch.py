"""Start a coding agent in a new shell from a host-validated choice."""

import json
import os
import pwd
import re
import shlex
import shutil
import tomllib
from dataclasses import dataclass
from pathlib import Path

from aiohttp import web

MODEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/\[\]-]{0,63}")
LARGEST_CONFIG = 32 * 1024 * 1024


@dataclass(frozen=True)
class Agent:
    command: str
    # An account is a configuration folder in the host user's home, selected through this variable.
    account_variable: str
    account_folder: str
    models: tuple[str, ...]
    permissions: dict[str, tuple[str, ...]]


AGENTS = {
    "claude": Agent("claude", "CLAUDE_CONFIG_DIR", ".claude", ("fable", "opus", "sonnet", "haiku"), {
        "plan": ("--permission-mode", "plan"),
        "manual": ("--permission-mode", "manual"),
        "accept-edits": ("--permission-mode", "acceptEdits"),
        "auto": ("--permission-mode", "auto"),
        "bypass": ("--dangerously-skip-permissions",),
    }),
    "codex": Agent("codex", "CODEX_HOME", ".codex", (), {
        "read-only": ("--sandbox", "read-only"),
        "ask": ("--sandbox", "workspace-write", "--ask-for-approval", "on-request"),
        "auto": ("--sandbox", "workspace-write", "--ask-for-approval", "never"),
        "bypass": ("--dangerously-bypass-approvals-and-sandbox",),
    }),
}


def login_shell():
    try:
        shell = pwd.getpwuid(os.getuid()).pw_shell
    except KeyError:
        shell = None
    return shell or os.environ.get("SHELL") or "/bin/sh"


def account_folders(agent, home):
    try:
        folders = sorted(home.glob(agent.account_folder + "*"))
    except OSError:
        return []
    # ".claude" and ".claude-work" are accounts; ".claude.json" and ".claudette" are not.
    return [folder for folder in folders
            if folder.name.removeprefix(agent.account_folder)[:1] in ("", "-") and folder.is_dir()]


def read_object(path):
    try:
        if path.stat().st_size > LARGEST_CONFIG:
            return {}
        value = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


def signed_in(tool, folder, home):
    """Return a short label for a signed-in account, "" when it has none, or None when signed out."""
    if tool == "claude":
        # The default folder keeps its account file beside it, in the home folder.
        settings = read_object(home / ".claude.json" if folder.name == ".claude" else folder / ".claude.json")
        account = settings.get("oauthAccount")
        if not isinstance(account, dict) or not account:
            return None
        organization = account.get("organizationName")
        # A personal plan names its organization after the e-mail address, which stays on the host.
        if (isinstance(organization, str) and organization.strip() and len(organization) <= 40
                and organization.isprintable() and "@" not in organization):
            return organization.strip()
        return ""
    return "" if (folder / "auth.json").is_file() else None


def accounts(tool, home):
    agent = AGENTS[tool]
    found = []
    for folder in account_folders(agent, home):
        label = signed_in(tool, folder, home)
        if label is None:
            continue
        name = folder.name.removeprefix(agent.account_folder).replace("-", " ").strip().title() or "Default"
        found.append({"id": folder.name, "name": f"{name} ({label})" if label else name})
    return found


def models(tool, home):
    agent = AGENTS[tool]
    found = list(agent.models)
    if tool == "codex":
        for folder in account_folders(agent, home):
            try:
                model = tomllib.loads((folder / "config.toml").read_text()).get("model")
            except (OSError, ValueError):
                continue
            if isinstance(model, str) and MODEL.fullmatch(model) and model not in found:
                found.append(model)
    return found


def options(search_path, home):
    return [{"id": tool, "models": models(tool, home), "permissions": list(agent.permissions),
             "accounts": accounts(tool, home)}
            for tool, agent in AGENTS.items() if shutil.which(agent.command, path=search_path)]


def launch_command(choice, search_path, home):
    """Validate a client's choice. Return its canonical record and the argument list for tmux."""
    if not isinstance(choice, dict) or set(choice) - {"tool", "model", "permissions", "account"}:
        raise web.HTTPBadRequest(text="Invalid agent choice.")
    tool, model, permissions, account = (choice.get(key) for key in ("tool", "model", "permissions", "account"))
    agent = AGENTS.get(tool) if isinstance(tool, str) else None
    if agent is None:
        raise web.HTTPBadRequest(text="Choose a supported agent.")
    if not shutil.which(agent.command, path=search_path):
        raise web.HTTPConflict(text="This agent is not installed on the host.")
    if model is not None and (not isinstance(model, str) or not MODEL.fullmatch(model)):
        raise web.HTTPBadRequest(text="Enter a model name using letters, digits, and . _ : / - [ ].")
    if permissions is not None and (not isinstance(permissions, str) or permissions not in agent.permissions):
        raise web.HTTPBadRequest(text="Choose a permission level this agent supports.")
    if account is not None and (not isinstance(account, str)
                                or account not in {item["id"] for item in accounts(tool, home)}):
        raise web.HTTPBadRequest(text="That account is unavailable on this host.")
    words = [agent.command]
    if account is not None:
        # env runs the installed program, so a shell function or alias that picks an account cannot override the choice.
        selection = ["-u", agent.account_variable] if account == agent.account_folder \
            else [f"{agent.account_variable}={home / account}"]
        words = ["env", *selection, agent.command]
    if tool == "codex":
        words.append("--no-alt-screen")
    if model is not None:
        words += ["--model", model]
    words += agent.permissions.get(permissions, ())
    shell = login_shell()
    # The agent runs in the user's interactive shell, and the shell stays when the agent exits.
    script = f"{shlex.join(words)}; exec {shlex.quote(shell)} -l"
    record = {"tool": tool, "model": model, "permissions": permissions, "account": account}
    return json.dumps(record, sort_keys=True), [shell, "-l", "-i", "-c", script]
