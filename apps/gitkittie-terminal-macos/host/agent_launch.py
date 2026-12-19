"""Start a coding agent in a new shell from a host-validated choice."""

import json
import os
import pwd
import re
import shlex
import shutil
import tomllib
from dataclasses import asdict, dataclass, field
from pathlib import Path

from aiohttp import web

MODEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/\[\]-]{0,63}")
CLAUDE_SESSION = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
LARGEST_CONFIG = 32 * 1024 * 1024


@dataclass(frozen=True)
class Capabilities:
    """What Terminal can do for an agent beyond starting its real TUI. A flag is true only when it is implemented and
    tested for that agent; the clients hide every feature whose flag is false."""
    state: bool = False          # working / idle / waiting, from hooks, journals or the screen
    approvals: bool = False      # permission requests answered from the Approval card
    mode: bool = False           # permission mode and model switched in the running TUI
    chat: bool = False           # Chat view read from the agent's transcript
    usage: bool = False          # subscription limits
    move: bool = False           # session moved to another host
    instructions: bool = False   # global instructions linked from the account's own file
    hooks: bool = False          # Agent Setup installs the activity hooks


@dataclass(frozen=True)
class Agent:
    command: str
    # An account is a configuration folder in the host user's home, selected through this variable.
    # An agent whose configuration cannot be redirected by one variable has none ("").
    account_variable: str
    account_folder: str
    models: tuple[str, ...]
    permissions: dict[str, tuple[str, ...]]
    label: str = ""
    # The flag that carries the chosen model.
    model_flag: str = "--model"
    # Words every launch carries, before the model and permission words.
    launch_words: tuple[str, ...] = ()
    # Models added from the "model" key of each account's config.toml.
    models_from_config: bool = False
    capabilities: Capabilities = field(default_factory=Capabilities)


CLAUDE_AND_CODEX = Capabilities(state=True, approvals=True, mode=True, chat=True, usage=True, move=True, instructions=True)

AGENTS = {
    "claude": Agent("claude", "CLAUDE_CONFIG_DIR", ".claude", ("fable", "opus", "sonnet", "haiku"), {
        "plan": ("--permission-mode", "plan"),
        "manual": ("--permission-mode", "manual"),
        "accept-edits": ("--permission-mode", "acceptEdits"),
        "auto": ("--permission-mode", "auto"),
        "bypass": ("--dangerously-skip-permissions",),
    }, label="Claude Code", capabilities=Capabilities(**{**asdict(CLAUDE_AND_CODEX), "hooks": True})),
    "codex": Agent("codex", "CODEX_HOME", ".codex", (), {
        "read-only": ("--sandbox", "read-only"),
        "ask": ("--sandbox", "workspace-write", "--ask-for-approval", "on-request"),
        "auto": ("--sandbox", "workspace-write", "--ask-for-approval", "never"),
        "bypass": ("--dangerously-bypass-approvals-and-sandbox",),
    }, label="Codex", launch_words=("--no-alt-screen",), models_from_config=True, capabilities=CLAUDE_AND_CODEX),
    # The agents below run their real TUI in tmux like the two above. Their flags come from each CLI's own documentation
    # or --help. None of them has state, approvals, mode switching, Chat, usage or move implemented here, so every
    # capability stays false and the clients show only the terminal.
    #
    # OpenCode 1.18 (tested here): `opencode --model provider/model`, `--agent plan`, `--auto`. Its credentials live in
    # the XDG data folder, which no single variable relocates, so it has no accounts.
    "opencode": Agent("opencode", "", "", (), {
        "plan": ("--agent", "plan"),
        "bypass": ("--auto",),
    }, label="OpenCode"),
    # Gemini CLI, from its CLI reference (not installed here, untested live): `--model` with the aliases auto, pro,
    # flash and flash-lite, and `--approval-mode default|auto_edit|yolo|plan`. No documented config-folder variable.
    "gemini": Agent("gemini", "", "", ("auto", "pro", "flash", "flash-lite"), {
        "plan": ("--approval-mode", "plan"),
        "manual": ("--approval-mode", "default"),
        "accept-edits": ("--approval-mode", "auto_edit"),
        "bypass": ("--approval-mode", "yolo"),
    }, label="Gemini CLI"),
    # Grok Build 0.2 (tested here with --help and `grok models`): `--model`, `--permission-mode`, and GROK_HOME to move
    # its configuration folder, which keeps the sign-in in auth.json.
    "grok": Agent("grok", "GROK_HOME", ".grok", ("grok-build",), {
        "plan": ("--permission-mode", "plan"),
        "manual": ("--permission-mode", "default"),
        "accept-edits": ("--permission-mode", "acceptEdits"),
        "auto": ("--permission-mode", "auto"),
        "bypass": ("--permission-mode", "bypassPermissions"),
    }, label="Grok"),
}


def login_shell():
    try:
        shell = pwd.getpwuid(os.getuid()).pw_shell
    except KeyError:
        shell = None
    return shell or os.environ.get("SHELL") or "/bin/sh"


def account_folders(agent, home):
    if not agent.account_variable or not agent.account_folder:
        return []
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
    if agent.models_from_config:
        for folder in account_folders(agent, home):
            try:
                model = tomllib.loads((folder / "config.toml").read_text()).get("model")
            except (OSError, ValueError):
                continue
            if isinstance(model, str) and MODEL.fullmatch(model) and model not in found:
                found.append(model)
    return found


def info(search_path, home):
    """Each installed agent's name and capability flags, for the clients to gate their features on."""
    return {tool: {"label": agent.label or tool, "capabilities": asdict(agent.capabilities)}
            for tool, agent in AGENTS.items() if shutil.which(agent.command, path=search_path)}


def options(search_path, home):
    return [{"id": tool, "models": models(tool, home), "permissions": list(agent.permissions),
             "accounts": accounts(tool, home)}
            for tool, agent in AGENTS.items() if shutil.which(agent.command, path=search_path)]


CREW_ROLES = ("master", "slave")
CREW_TOOLS = ("claude", "codex")
CREW_HANDLE = re.compile(r"(claude|codex)-[a-z0-9][a-z0-9-]{0,29}")
DEVICE = re.compile(r"[a-z0-9][a-z0-9-]{0,23}")
CREW_MEMBERS_MAX = 12


def device_name(home):
    """This machine's short name in agent handles (`pro`, `air`, `vps`): ~/.config/gitkittie/device, else the host name."""
    try:
        named = (Path(home) / ".config" / "gitkittie" / "device").read_text(encoding="utf-8").strip().lower()
    except OSError:
        named = ""
    if DEVICE.fullmatch(named):
        return named
    label = re.sub(r"[^a-z0-9-]+", "-", os.uname().nodename.split(".")[0].lower()).strip("-")[:24]
    return label if DEVICE.fullmatch(label) else "host"


def agent_handle(tool, home):
    """The Tasks handle of an agent on this machine (crew and board-listen skills): `<tool>-<device>`."""
    return f"{tool}-{device_name(home)}" if tool in CREW_TOOLS else None


def crew_handle(tool, home, wanted, taken):
    """The handle a crew member goes by: `<tool>-<device>`, or when another agent of the same tool on this device
    already holds that on the board, the next free `<tool>-<device>-2`, `-3`, … (GITKITTIE-208).

    `wanted` (the handle the member had, or Terminal picked) is kept when it is one of this device's and free."""
    base = agent_handle(tool, home)
    if base is None:
        return None
    if isinstance(wanted, str) and wanted not in taken and (
            wanted == base or re.fullmatch(re.escape(base) + r"-([2-9]|[1-9][0-9])", wanted)):
        return wanted
    for number in range(1, 100):
        handle = base if number == 1 else f"{base}-{number}"
        if handle not in taken:
            return handle
    raise web.HTTPConflict(text=f"Too many {tool} agents on this device are in this crew.")


def crew_choice(tool, crew):
    """Validate a crew role: {"role": "master" | "slave", "board": board name, optional "members", optional "handle"}.

    `members` names the rest of the crew as Sil set it in Terminal ([{"handle", "role"}]), so the
    member learns about the others. Return it canonical, or None."""
    if crew is None:
        return None
    if tool not in CREW_TOOLS:
        raise web.HTTPBadRequest(text="Only Claude Code and Codex can join a crew.")
    if not isinstance(crew, dict) or not {"role", "board"} <= set(crew) <= {"role", "board", "members", "handle"} \
            or crew["role"] not in CREW_ROLES:
        raise web.HTTPBadRequest(text="A crew role is master or slave, on a board.")
    board = crew["board"].strip() if isinstance(crew["board"], str) else ""
    if not board or len(board) > 80 or not board.isprintable() or board.startswith("-"):
        raise web.HTTPBadRequest(text="Enter the crew's board name (up to 80 printable characters).")
    canonical = {"role": crew["role"], "board": board}
    handle = crew.get("handle")
    if handle is not None:
        if not isinstance(handle, str) or not CREW_HANDLE.fullmatch(handle) or not handle.startswith(f"{tool}-"):
            raise web.HTTPBadRequest(text=f"A crew handle is {tool}-<device>, with an optional number.")
        canonical["handle"] = handle
    members = crew.get("members")
    if members is not None:
        if not isinstance(members, list) or len(members) > CREW_MEMBERS_MAX or not all(
                isinstance(member, dict) and set(member) == {"handle", "role"} and isinstance(member["handle"], str)
                and CREW_HANDLE.fullmatch(member["handle"]) and member["role"] in CREW_ROLES for member in members):
            raise web.HTTPBadRequest(text="Crew members are agent handles (claude-pro, codex-vps, …), each master or slave.")
        if crew["role"] == "master" and any(member["role"] == "master" for member in members):
            raise web.HTTPBadRequest(text="A crew has one master.")
        unique = {member["handle"]: member["role"] for member in members}
        if unique:
            canonical["members"] = [{"handle": handle, "role": role} for handle, role in sorted(unique.items())]
    return canonical


def crew_prompt(tool, crew, home):
    """The first message of a crew member, new or restored: the crew skill (Agents/skills/crew) catches up and listens.

    It carries the member's own handle and, when Terminal named them, the other members."""
    handle = crew.get("handle") or agent_handle(tool, home)
    others = ", ".join(f"{member['handle']} {member['role']}" for member in crew.get("members", ()) if member["handle"] != handle)
    if tool == "claude":
        return f"/crew {crew['role']} {crew['board']} as {handle}" + (f" with {others}" if others else "")
    return (f"Use the crew skill: you are the crew {crew['role']} on the {crew['board']} board, as {handle}."
            + (f" The other members: {others}." if others else "") + " Catch up, then listen.")


def crew_leave_prompt(board):
    """Tells a member it left the crew: it stops listening and takes no more crew cards."""
    return (f"Leave the crew on the {board} board: stop listening to it and take no more crew cards. "
            "Finish or hand back the card you hold.")


def launch_command(choice, search_path, home, taken=frozenset()):
    """Validate a client's choice. Return its canonical record and the argument list for tmux."""
    if not isinstance(choice, dict) or set(choice) - {"tool", "model", "permissions", "account", "crew"}:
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
    crew = crew_choice(tool, choice.get("crew"))
    if crew:
        # `taken`: the handles other running agents on this host hold on the crew's board.
        crew["handle"] = crew_handle(tool, home, crew.get("handle"), taken(crew["board"]) if callable(taken) else taken)
    words = [agent.command]
    if account is not None:
        # env runs the installed program, so a shell function or alias that picks an account cannot override the choice.
        selection = ["-u", agent.account_variable] if account == agent.account_folder \
            else [f"{agent.account_variable}={home / account}"]
        words = ["env", *selection, agent.command]
    words += agent.launch_words
    if model is not None:
        words += [agent.model_flag, model]
    words += agent.permissions.get(permissions, ())
    record = {"tool": tool, "model": model, "permissions": permissions, "account": account}
    if crew:
        words.append(crew_prompt(tool, crew, home))
        record["crew"] = crew
    return json.dumps(record, sort_keys=True), shell_command(words)


def shell_command(words):
    """Run words in the user's interactive login shell, which stays when the program exits."""
    shell = login_shell()
    return [shell, "-l", "-i", "-c", f"{shlex.join(words)}; exec {shlex.quote(shell)} -l"]


def claude_resume_command(session_id, account, model, permissions, home, crew=None):
    """The argument list that resumes one Claude Code conversation, built only from values the host stored."""
    agent = AGENTS["claude"]
    if not CLAUDE_SESSION.fullmatch(session_id or "") or account not in {folder.name for folder in account_folders(agent, home)}:
        raise web.HTTPConflict(text="The saved Claude Code conversation could not be verified.")
    if model is not None and (not isinstance(model, str) or not MODEL.fullmatch(model)):
        raise web.HTTPConflict(text="The saved Claude Code model could not be verified.")
    if permissions is not None and permissions not in agent.permissions:
        raise web.HTTPConflict(text="The saved Claude Code permission level could not be verified.")
    selection = ["-u", agent.account_variable] if account == agent.account_folder \
        else [f"{agent.account_variable}={home / account}"]
    words = ["env", *selection, agent.command, "--resume", session_id]
    if model is not None:
        words += ["--model", model]
    words += agent.permissions.get(permissions, ())
    # A crew member resumes on duty: the same first message catches up and starts listening again.
    crew = crew_choice("claude", crew) if crew else None
    if crew:
        words.append(crew_prompt("claude", crew, home))
    return shell_command(words)
