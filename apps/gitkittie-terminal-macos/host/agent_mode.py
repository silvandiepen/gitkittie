"""Read and change the permission mode and model of a running Claude Code or Codex session.

Both are read from the agent's own terminal screen and changed with the agent's own controls, typed into its
pane: Claude Code cycles permission modes with Shift+Tab and takes `/model <name>`; Codex opens a numbered
popup for `/permissions` and takes `/model <name>`. Nothing here trusts a guess: after every change the screen
is read again, and a change that the agent did not confirm is reported as a failure, never as a success.

Screens are plain text captured with `tmux capture-pane -e`, so dim placeholder text can be told from a draft.
Only a mode and a model name ever leave this module, never screen text.
"""

import asyncio
import re
import time
from dataclasses import dataclass
from typing import NamedTuple, Protocol

from aiohttp import web

ANSI = re.compile(r"\x1b\[[0-9;:?]*[A-Za-z]")
RULE = re.compile(r"─{4,}")
CLAUDE_FAMILIES = ("fable", "opus", "sonnet", "haiku")
# What the footer says, by launch vocabulary. Claude Code 2.1.337 also prints "manual mode on".
CLAUDE_LABELS = (
    ("bypass permissions on", "bypass"),
    ("accept edits on", "accept-edits"),
    ("auto-accept edits on", "accept-edits"),
    ("plan mode on", "plan"),
    ("auto mode on", "auto"),
    ("manual mode on", "manual"),
)
# Claude Code's hooks name modes in camel case.
HOOK_MODES = {"default": "manual", "manual": "manual", "acceptEdits": "accept-edits", "plan": "plan",
              "auto": "auto", "bypassPermissions": "bypass"}
# Codex's own names for its permission presets, which vary slightly between releases.
CODEX_LABELS = (
    ("read-only", re.compile(r"read[ -]only", re.I)),
    ("bypass", re.compile(r"full access", re.I)),
    ("auto", re.compile(r"approve for me|auto[ -]?review", re.I)),
    ("ask", re.compile(r"ask for approval|default", re.I)),
)
CODEX_POPUP_ROW = re.compile(r"^\s*[›>]?\s*(\d{1,2})\.\s+(.*?)(\s+\(current\))?(?:\s{2,}.*)?$")
CODEX_FOOTER = re.compile(r"^\s*(?P<model>[A-Za-z][\w.\-]*)(?:\s+(?P<effort>minimal|low|medium|high|xhigh|none))?\s+·\s")
CODEX_PLACEHOLDER = re.compile(r"[›>]\s+Ask Codex to do anything")
MODEL_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/\[\]-]{0,63}")

CLAUDE_PERMISSIONS = ("plan", "manual", "accept-edits", "auto", "bypass")
CODEX_PERMISSIONS = ("read-only", "ask", "auto", "bypass")


def permissions_for(agent):
    return CLAUDE_PERMISSIONS if agent == "claude" else CODEX_PERMISSIONS if agent == "codex" else ()


class ModeError(Exception):
    """A change that was refused or not confirmed, with a message fit to show the user."""

    def __init__(self, message, status=409):
        super().__init__(message)
        self.message = message
        self.status = status

    def http(self):
        return {400: web.HTTPBadRequest, 403: web.HTTPForbidden, 409: web.HTTPConflict,
                504: web.HTTPGatewayTimeout}.get(self.status, web.HTTPConflict)(text=self.message)


class Pane(Protocol):
    async def screen(self) -> str: ...
    async def keys(self, *names: str) -> None: ...
    async def text(self, value: str) -> None: ...


class ClaudeView(NamedTuple):
    permission: str | None
    model: str | None
    model_label: str | None
    running: bool
    prompt_empty: bool


class CodexView(NamedTuple):
    model: str | None
    model_label: str | None
    effort: str | None
    idle: bool


class Popup(NamedTuple):
    title: str
    rows: list  # (number, label, current)


def plain(raw):
    return ANSI.sub("", raw)


def claude_view(raw: str) -> ClaudeView | None:
    """The state of Claude Code's prompt box and footer, or None when the screen is not that."""
    raw_lines = raw.splitlines()
    lines = [plain(line).rstrip() for line in raw_lines]
    rules = [index for index, line in enumerate(lines) if RULE.fullmatch(line.strip())]
    if len(rules) < 2:
        return None
    bottom = rules[-1]
    top = next((index for index in reversed(rules[:-1]) if lines[index + 1:index + 2]
                and lines[index + 1].lstrip().startswith("❯")), None)
    if top is None or top + 1 >= bottom:
        return None
    footer = [line.strip() for line in lines[bottom + 1:] if line.strip()][:3]
    if not footer:
        return None
    text = " ".join(footer)
    permission = next((mode for label, mode in CLAUDE_LABELS if label in text), None)
    if permission is None and "? for shortcuts" in text:
        permission = "manual"
    model = label = None
    first = footer[0]
    if not first.startswith(("⏵", "⏸", "?")) and not any(label in first for label, _ in CLAUDE_LABELS):
        label = first.split(" · ")[0].strip()[:60] or None
        family = re.match(r"([A-Za-z]+)", label or "")
        model = family[1].lower() if family and family[1].lower() in CLAUDE_FAMILIES else None
    if permission is None and label is None:
        return None
    running = "esc to interrupt" in text
    prompt = raw_lines[top + 1]
    after = prompt.split("❯", 1)[1] if "❯" in prompt else ""
    empty = not plain(after).strip() or bool(re.fullmatch(r"\s*(?:\x1b\[[0-9;]*m)*\x1b\[2m[^\x1b]*(?:\x1b\[[0-9;]*m)*\s*", after))
    # A draft that continues on later lines is never empty.
    if empty and any(line.strip() for line in lines[top + 2:bottom]):
        empty = False
    return ClaudeView(permission, model, label, running, empty)


def codex_view(raw: str) -> CodexView | None:
    lines = [plain(line).rstrip() for line in raw.splitlines()]
    prompt = next((index for index in range(len(lines) - 1, -1, -1) if lines[index].lstrip().startswith("›")), None)
    if prompt is None:
        return None
    idle = bool(CODEX_PLACEHOLDER.fullmatch(lines[prompt].strip()))
    working = any(re.fullmatch(r"\s*[•◦]\s+(?:Working|Thinking|Reconnecting[^()]*)\s+\([^)]*\besc to interrupt\)", line)
                  for line in lines[-12:])
    footer = next((line for line in lines[prompt + 1:] if line.strip()), "")
    found = CODEX_FOOTER.match(footer)
    if found is None:
        return CodexView(None, None, None, idle and not working)
    return CodexView(found["model"].lower(), found["model"], found["effort"], idle and not working)


def codex_popup(raw: str) -> Popup | None:
    """A numbered Codex selection popup: its title and rows as (number, label, is current)."""
    lines = [plain(line).rstrip() for line in raw.splitlines()]
    end = next((index for index in range(len(lines) - 1, -1, -1) if re.search(r"enter select|enter confirm", lines[index])), None)
    if end is None:
        return None
    rows, start = [], end
    for index in range(end - 1, -1, -1):
        found = CODEX_POPUP_ROW.match(lines[index])
        if found:
            rows.insert(0, (int(found[1]), found[2].strip(), bool(found[3])))
            start = index
        elif rows and lines[index].startswith(" " * 8):
            continue  # a wrapped description
        elif rows:
            break
    if not rows:
        return None
    title = next((line.strip() for line in reversed(lines[:start]) if line.strip()), "")
    return Popup(title, rows)


def codex_permission(label):
    return next((mode for mode, pattern in CODEX_LABELS if pattern.search(label)), None)


def hook_permission(value):
    return HOOK_MODES.get(value) if isinstance(value, str) else None


def agent_mode_fields(agent, raw):
    """The mode facts a screen shows for `agent`, as session payload fields. Empty when the screen shows none."""
    if agent == "claude":
        view = claude_view(raw)
        if view is None:
            return {}
        fields = {"agent_permission": view.permission, "agent_permission_source": "screen" if view.permission else None,
                  "agent_model": view.model, "agent_model_label": view.model_label}
    elif agent == "codex":
        view = codex_view(raw)
        if view is None or view.model is None:
            return {}
        fields = {"agent_model": view.model, "agent_model_label": view.model_label}
    else:
        return {}
    return {key: value for key, value in fields.items() if value is not None}


SPINNER = re.compile(r"^\W*([A-Z][\w' -]{2,40}?)\u2026?\s*\([^)]*esc to interrupt")


def screen_activity(raw):
    """The agent's own spinner line ("✻ Pondering… (12s · esc to interrupt)"), or None when it shows none.

    Returns {"label": "Pondering", "compacting": False}. Only the last lines are read, so scrollback never counts.
    """
    for line in reversed([plain(item).strip() for item in raw.splitlines()][-30:]):
        match = SPINNER.match(line)
        if match:
            label = match[1].strip()
            return {"label": label, "compacting": label.lower().startswith("compacting")}
    return None


class TmuxPane:
    """One tmux pane, read with escape sequences kept and typed into through send-keys."""

    def __init__(self, tmux, socket, target):
        self.tmux, self.socket, self.target = tmux, socket, target

    async def screen(self):
        code, out, _ = await self.tmux.run(self.socket, "capture-pane", "-p", "-e", "-t", self.target)
        if code:
            raise ModeError("The host could not read the session's screen.", 409)
        return out.decode("utf-8", errors="replace")

    async def keys(self, *names):
        code, _, _ = await self.tmux.run(self.socket, "send-keys", "-t", self.target, *names)
        if code:
            raise ModeError("The host could not send keys to the session.", 409)

    async def text(self, value):
        code, _, _ = await self.tmux.run(self.socket, "send-keys", "-t", self.target, "-l", "--", value)
        if code:
            raise ModeError("The host could not type into the session.", 409)


@dataclass
class Timing:
    """How long to wait for an agent to redraw. Tests shrink it."""
    settle: float = 0.25
    redraw: float = 2.0
    poll: float = 0.1


async def until(pane, parse, accept, timing, *, deadline=None):
    """Read the screen until parse() of it satisfies accept(), returning that parse, or the last one on timeout."""
    stop = time.monotonic() + (timing.redraw if deadline is None else deadline)
    while True:
        view = parse(await pane.screen())
        if accept(view) or time.monotonic() >= stop:
            return view
        await asyncio.sleep(timing.poll)


def require_claude_prompt(view):
    if view is None:
        raise ModeError("Claude Code is not at its prompt (a menu or question is open). Answer it in the terminal first.")
    return view


async def change_claude_permission(pane, wanted, timing=Timing(), *, still_allowed=lambda: True):
    """Cycle Claude Code's modes with Shift+Tab until the footer shows `wanted`. Returns the confirmed mode."""
    view = require_claude_prompt(claude_view(await pane.screen()))
    if view.permission is None:
        raise ModeError("The host could not read Claude Code's current permission mode.")
    start = current = view.permission
    if current == wanted:
        return current
    seen = [current]
    for _ in range(len(CLAUDE_PERMISSIONS) + 1):
        if not still_allowed():
            raise ModeError("Input control changed. Take input again and retry.")
        await pane.keys("BTab")
        await asyncio.sleep(timing.settle)
        view = await until(pane, claude_view, lambda v: v is not None and v.permission not in (None, current), timing)
        if view is None:
            raise ModeError("Claude Code showed a menu or question while changing modes. "
                            "Its mode may have changed: check the footer.")
        if view.permission in (None, current):
            raise ModeError("Claude Code did not react to Shift+Tab. Is it busy with a question or a menu?", 504)
        current = view.permission
        if current == wanted:
            return current
        if current in seen:
            break
        seen.append(current)
    if wanted == "bypass":
        raise ModeError("Bypass permissions is not part of this session's Shift+Tab cycle. Claude Code only offers it "
                        "when the session was started with bypass allowed. The mode is "
                        f"{current.replace('-', ' ')}.")
    raise ModeError(f"Claude Code never reached {wanted.replace('-', ' ')} (it went through "
                    f"{', '.join(item.replace('-', ' ') for item in seen)}). The mode is {current.replace('-', ' ')}; "
                    f"it started as {start.replace('-', ' ')}.")


def same_model(footer_label, footer_model, wanted):
    clean = lambda value: re.sub(r"[^a-z0-9]", "", (value or "").lower())
    return footer_model == wanted.lower() or (bool(clean(wanted)) and clean(footer_label) == clean(wanted))


async def change_claude_model(pane, wanted, timing=Timing()):
    view = require_claude_prompt(claude_view(await pane.screen()))
    if view.running:
        raise ModeError("Claude Code is working. Change the model when it is waiting at its prompt.")
    if not view.prompt_empty:
        raise ModeError("The prompt has text in it. Send or clear it first, then change the model.")
    if view.model is not None and view.model == wanted.lower():
        return view.model
    await pane.text(f"/model {wanted}")
    await asyncio.sleep(timing.settle)
    await pane.keys("Enter")
    view = await until(pane, claude_view, lambda v: v is not None and same_model(v.model_label, v.model, wanted), timing,
                       deadline=timing.redraw * 2)
    if view is None or not same_model(view.model_label, view.model, wanted):
        raise ModeError("Claude Code did not confirm the model change. Check the terminal.", 504)
    return view.model or view.model_label


async def open_codex_popup(pane, command, timing):
    await pane.text(command)
    await asyncio.sleep(timing.settle)
    await pane.keys("Enter")
    popup = await until(pane, codex_popup, lambda value: value is not None, timing)
    if popup is None:
        # Remove only what was typed here: the composer was empty before.
        await pane.keys("Escape")
        await pane.keys("C-u")
        raise ModeError(f"Codex did not open its {command} list.", 504)
    return popup


async def read_codex_permission(pane, timing):
    popup = await open_codex_popup(pane, "/permissions", timing)
    current = next((codex_permission(label) for _, label, is_current in popup.rows if is_current), None)
    await pane.keys("Escape")
    await until(pane, codex_view, lambda view: view is not None and view.idle, timing)
    return current, popup


async def change_codex_permission(pane, wanted, timing=Timing(), *, still_allowed=lambda: True):
    view = codex_view(await pane.screen())
    if view is None or not view.idle:
        raise ModeError("Codex is working or has text in its prompt. Change permissions when it waits with an empty prompt.")
    popup = await open_codex_popup(pane, "/permissions", timing)
    current = next((codex_permission(label) for _, label, is_current in popup.rows if is_current), None)
    target = next((number for number, label, _ in popup.rows if codex_permission(label) == wanted), None)
    if target is None:
        await pane.keys("Escape")
        raise ModeError("This Codex version does not offer that permission level.")
    if current == wanted:
        await pane.keys("Escape")
        return current
    if not still_allowed():
        await pane.keys("Escape")
        raise ModeError("Input control changed. Take input again and retry.")
    await pane.keys(str(target))
    if wanted == "bypass":
        # Codex asks once more before it gives full access.
        confirm = await until(pane, codex_popup, lambda value: value is not None and any(
            re.search(r"continue anyway|^yes", label, re.I) for _, label, _ in value.rows), timing)
        row = next((number for number, label, _ in confirm.rows if re.search(r"continue anyway|^yes", label, re.I)), None) \
            if confirm else None
        if row is None:
            await pane.keys("Escape")
            raise ModeError("Codex did not show its full access confirmation.", 504)
        await pane.keys(str(row))
    await until(pane, codex_view, lambda value: value is not None and value.idle, timing)
    confirmed, _ = await read_codex_permission(pane, timing)
    if confirmed != wanted:
        raise ModeError("Codex did not confirm the permission change. Check the terminal.", 504)
    return confirmed


async def change_codex_model(pane, wanted, timing=Timing()):
    view = codex_view(await pane.screen())
    if view is None or not view.idle:
        raise ModeError("Codex is working or has text in its prompt. Change the model when it waits with an empty prompt.")
    if same_model(view.model_label, view.model, wanted):
        return view.model
    await pane.text(f"/model {wanted}")
    await asyncio.sleep(timing.settle)
    await pane.keys("Enter")
    view = await until(pane, codex_view, lambda v: v is not None and v.idle and same_model(v.model_label, v.model, wanted),
                       timing, deadline=timing.redraw * 2)
    if view is None or not same_model(view.model_label, view.model, wanted):
        # An unknown name leaves its message in the composer's history, not in the draft.
        raise ModeError("Codex did not switch to that model. Check the name in the terminal.", 504)
    return view.model
