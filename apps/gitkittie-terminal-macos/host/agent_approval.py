"""Find and answer a permission request that Claude Code or Codex is showing in a session's pane.

The truth is the agent's own screen: a request counts only while its dialog is on the captured screen, and an answer
is sent only after the same dialog (the same fingerprint) was read again immediately before the keys. A Claude Code
`PermissionRequest` hook, when installed, adds the exact tool name and the full command or path; it is used only when
it agrees with what the screen shows. Screens are plain text from `tmux capture-pane`; a request leaves this module as
a tool, a short summary, the command or path, and the offered choices, never as raw screen text beyond that.
"""

import asyncio
import hashlib
import re
from typing import NamedTuple
from urllib.parse import urlsplit

import agent_mode
from agent_mode import ModeError, plain

RULE = re.compile(r"─{8,}")
DASHED = re.compile(r"╌{8,}")
OPTION_ROW = re.compile(r"^(?P<lead>\s*(?:[❯›>]\s+)?)(?P<number>[1-9])\.\s+(?P<label>\S.*)$")
SHORTCUT = re.compile(r"\s*\((?:y|p|a|n|esc|shift\+tab|ctrl\+[a-z])\)\s*$", re.I)
CLAUDE_QUESTION = re.compile(r"^(?:Do you want to .+|Allow .+)\?$")
CLAUDE_FOOTER = re.compile(r"^(?:Esc|ctrl\+|Tab to|Enter to|Press )", re.I)
CODEX_HEADINGS = {
    "Would you like to run the following command?": "Bash",
    "Would you like to make the following edits?": "Edit",
    "Would you like to grant these permissions?": "Permissions",
}
CODEX_FOOTER = re.compile(r"^Press enter to confirm or esc to cancel$", re.I)
CLAUDE_HEADINGS = (
    (re.compile(r"^Bash command\b", re.I), "Bash"),
    (re.compile(r"^(?:Edit|Update) (?:file|notebook)\b", re.I), "Edit"),
    (re.compile(r"^(?:Create|Write) (?:file|notebook)\b", re.I), "Write"),
    (re.compile(r"^Read file\b", re.I), "Read"),
    (re.compile(r"^Fetch\b", re.I), "WebFetch"),
    (re.compile(r"^(?:Web search|Search)\b", re.I), "WebSearch"),
    (re.compile(r"^Tool use\b", re.I), "MCP"),
)
HOOK_TOOLS = {"Bash": "Bash", "Edit": "Edit", "MultiEdit": "Edit", "NotebookEdit": "Edit", "Write": "Write",
              "Read": "Read", "WebFetch": "WebFetch", "WebSearch": "WebSearch"}
LARGEST_DETAIL = 4000
LARGEST_SUMMARY = 200
LARGEST_NOTE = 500
KINDS = ("allow", "allow_always", "deny")


class Choice(NamedTuple):
    number: int
    label: str
    kind: str
    selected: bool = False


class Approval(NamedTuple):
    id: str
    agent: str
    tool: str
    summary: str
    detail: str
    choices: tuple
    note: bool  # a denial can carry a note that the agent reads

    def payload(self):
        return {"id": self.id, "agent": self.agent, "tool": self.tool, "summary": self.summary, "detail": self.detail,
                "choices": [{"id": str(choice.number), "label": choice.label, "kind": choice.kind}
                            for choice in self.choices],
                "note": self.note}


def classify(agent, label):
    """allow, allow_always or deny for an option label; None for anything else (a mode switch, a question)."""
    text = label.lower()
    if text.startswith("no"):
        return "deny"
    if not text.startswith("yes"):
        return None
    if "switch to auto mode" in text or "clear context" in text:
        return None
    if ("don't ask again" in text or "do not ask again" in text or "allow all" in text
            or "switch to accept edits" in text or "during this session" in text or "for this session" in text):
        return "allow_always"
    return "allow"


def clean_label(label):
    return " ".join(SHORTCUT.sub("", label).split())


def read_options(lines, start, selected_marks):
    """The numbered rows from `start` on, with wrapped continuations joined. (rows, index after the last one)."""
    rows, index, column = [], start, None
    while index < len(lines):
        found = OPTION_ROW.match(lines[index])
        if found:
            number = int(found["number"])
            if column is None:
                column = len(found["lead"])
            elif len(found["lead"]) != column or number != rows[-1][0] + 1:
                break
            rows.append([number, found["label"].strip(), any(mark in found["lead"] for mark in selected_marks)])
        elif rows and lines[index].strip() and len(lines[index]) - len(lines[index].lstrip()) > column:
            rows[-1][1] += " " + lines[index].strip()
        else:
            break
        index += 1
    return rows, index


def build_choices(agent, rows):
    choices = []
    for number, label, selected in rows:
        kind = classify(agent, label)
        if kind is not None:
            choices.append(Choice(number, clean_label(label), kind, selected))
    return tuple(choices)


def fingerprint(agent, parts, rows):
    """A short id of what is asked and offered. Whitespace is ignored, so the id survives re-wrapping at another width."""
    squeeze = lambda text: "".join(text.split())
    body = "\n".join(squeeze(part) for part in parts if part.strip())
    # A denial's row changes while its note is edited, so it counts by kind, not by text.
    options = "\n".join(f"{number}.{'deny' if classify(agent, label) == 'deny' else squeeze(label)}"
                        for number, label, _ in rows)
    return hashlib.sha256(f"{agent}\n{body}\n{options}".encode()).hexdigest()[:16]


def usable(choices):
    kinds = {choice.kind for choice in choices}
    return "allow" in kinds and "deny" in kinds and sum(choice.kind == "allow" for choice in choices) == 1


def clip(text, limit):
    text = text.strip()
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


def claude_approval(lines):
    """The Claude Code permission dialog at the bottom of the screen, or None."""
    question = next((index for index in range(len(lines) - 1, -1, -1)
                     if CLAUDE_QUESTION.match(lines[index].strip())), None)
    if question is None:
        return None
    rows, end = read_options(lines, question + 1, ("❯",))
    if len(rows) < 2 or sum(row[2] for row in rows) != 1:
        return None
    rest = [line.strip() for line in lines[end:] if line.strip()]
    if len(rest) > 2 or not all(CLAUDE_FOOTER.match(line) for line in rest):
        return None
    choices = build_choices("claude", rows)
    if not usable(choices):
        return None
    top = next((index for index in range(question - 1, -1, -1) if RULE.fullmatch(lines[index].strip())), None)
    region = [line.strip() for line in lines[(top + 1 if top is not None else max(0, question - 12)):question]]
    heading = next((line for line in region if line), "")
    tool = next((name for pattern, name in CLAUDE_HEADINGS if pattern.match(heading)), None)
    body_lines = region[region.index(heading) + 1:] if heading in region else region
    parts, current = [], []
    for line in body_lines:
        if DASHED.fullmatch(line):
            parts.append(current)
            current = []
        else:
            current.append(line)
    parts.append(current)
    flat = lambda block: "\n".join(line for line in block if line).strip()
    if len(parts) >= 3:
        summary, detail = flat(parts[0]), flat(parts[1])
    else:
        summary, detail = "", flat([line for block in parts for line in block])
    if tool is None:
        tool = "Tool"
    if tool == "Bash" and not summary:
        summary = detail.split("\n", 1)[0]
    if not summary:
        summary = lines[question].strip()
    note = any(line.strip().startswith("Esc to cancel") and "Tab to amend" in line for line in lines[end:])
    parts_for_id = [heading, summary, detail, lines[question]]
    return Approval(fingerprint("claude", parts_for_id, rows), "claude", tool, clip(summary, LARGEST_SUMMARY),
                    clip(detail, LARGEST_DETAIL), choices, note)


def codex_approval(lines):
    """The Codex approval popup at the bottom of the screen, or None."""
    footer = next((index for index in range(len(lines) - 1, -1, -1) if lines[index].strip()), None)
    if footer is None or not CODEX_FOOTER.match(lines[footer].strip()):
        return None
    heading = next((index for index in range(footer - 1, -1, -1) if lines[index].strip() in CODEX_HEADINGS), None)
    if heading is None:
        return None
    first = next((index for index in range(heading + 1, footer) if OPTION_ROW.match(lines[index])), None)
    if first is None:
        return None
    rows, end = read_options(lines, first, ("›",))
    if len(rows) < 2 or sum(row[2] for row in rows) != 1 or any(line.strip() for line in lines[end:footer]):
        return None
    choices = build_choices("codex", rows)
    if not usable(choices):
        return None
    tool = CODEX_HEADINGS[lines[heading].strip()]
    context = [line.strip() for line in lines[heading + 1:first]]
    reason = next((line.removeprefix("Reason:").strip() for line in context if line.startswith("Reason:")), "")
    command, destination, mode = [], [], None
    for line in context:
        if line.startswith("$ "):
            mode = command
            command.append(line[2:])
        elif line.startswith("Destination:"):
            mode = destination
            destination.append(line.removeprefix("Destination:").strip())
        elif not line or re.match(r"^(?:Environment|Reason|Description):", line):
            mode = None
        elif mode is not None:
            mode.append(line)
    # Codex wraps a long path at the terminal width without a break to restore.
    detail = "\n".join(command) if command else "".join(destination) or "\n".join(line for line in context if line)
    summary = reason or (detail.split("\n", 1)[0] if detail else lines[heading].strip())
    return Approval(fingerprint("codex", [lines[heading], *context], rows), "codex", tool, clip(summary, LARGEST_SUMMARY),
                    clip(detail, LARGEST_DETAIL), choices, False)


def detect(agent, raw):
    """The permission request `agent` shows on this captured screen, or None."""
    if agent not in ("claude", "codex") or not raw:
        return None
    lines = [plain(line).rstrip() for line in raw.splitlines()]
    while lines and not lines[-1].strip():
        lines.pop()
    return (claude_approval if agent == "claude" else codex_approval)(lines) if lines else None


def hook_text(value, limit):
    return clip(value.replace("\r", ""), limit) if isinstance(value, str) else ""


def hook_request(event):
    """What a PermissionRequest hook event says about the request, for the hook state; None when it says nothing usable."""
    name, given = event.get("tool_name"), event.get("tool_input")
    given = given if isinstance(given, dict) else {}
    if not isinstance(name, str) or not re.fullmatch(r"[A-Za-z0-9_.:-]{1,120}", name):
        return None
    tool = HOOK_TOOLS.get(name, "MCP" if name.startswith("mcp__") else "Tool")
    if tool == "Bash":
        detail = hook_text(given.get("command"), LARGEST_DETAIL // 2)
        summary = hook_text(given.get("description"), LARGEST_SUMMARY) or detail.split("\n", 1)[0]
    elif tool in ("Edit", "Write", "Read"):
        detail = hook_text(given.get("file_path") or given.get("notebook_path"), 400)
        summary = detail
    elif tool == "WebFetch":
        detail = hook_text(given.get("url"), 400)
        summary = detail
    elif tool == "WebSearch":
        detail = hook_text(given.get("query"), 400)
        summary = detail
    else:
        detail = hook_text(", ".join(f"{key}: {value}" for key, value in given.items()
                                      if isinstance(value, (str, int, float, bool))), 800)
        summary = name.removeprefix("mcp__").replace("__", " · ") if tool == "MCP" else name
    return {"name": name, "tool": tool, "summary": clip(summary, LARGEST_SUMMARY), "detail": detail}


def hook_agrees(approval, hook):
    """True when the hook's request is the one on screen: same kind of tool and the same command, path or address."""
    tool, detail = hook.get("tool"), hook.get("detail")
    if not isinstance(tool, str) or not isinstance(detail, str) or not detail:
        return False
    if approval.tool not in (tool, "Tool") and not (tool == "MCP" and approval.tool == "Tool"):
        return False
    shown = " ".join((approval.summary + " " + approval.detail).split())
    wanted = " ".join(detail.split())
    if tool == "Bash":
        screen = " ".join(approval.detail.split()).rstrip("…").rstrip()
        return bool(screen) and (wanted.startswith(screen) or screen.startswith(wanted))
    if tool in ("Edit", "Write", "Read"):
        return wanted.rsplit("/", 1)[-1] in shown
    if tool == "WebFetch":
        return (urlsplit(wanted).hostname or wanted) in shown
    if tool == "WebSearch":
        return wanted in shown
    return tool == "MCP"


def with_hook(approval, hook):
    """Prefer the hook's exact tool and command when it describes the request on screen; otherwise keep the screen's."""
    if approval is None or approval.agent != "claude" or not isinstance(hook, dict) or not hook_agrees(approval, hook):
        return approval
    summary = hook.get("summary") if isinstance(hook.get("summary"), str) and hook["summary"] else approval.summary
    detail = hook["detail"] if hook["tool"] in ("Bash", "MCP") else approval.detail
    return approval._replace(tool=hook["tool"], summary=summary, detail=detail or approval.detail)


def clean_note(value):
    if not isinstance(value, str):
        raise ModeError("The note must be text.", 400)
    note = " ".join(value.split())
    if not note or len(note) > LARGEST_NOTE or not note.isprintable():
        raise ModeError(f"Write a note of up to {LARGEST_NOTE} characters.", 400)
    return note


async def read_approval(pane, agent):
    return detect(agent, await pane.screen())


async def answer(pane, agent, approval_id, choice_id, note, timing=agent_mode.Timing(), *, still_allowed=lambda: True):
    """Send `choice_id` for the request `approval_id`, only while that same dialog is on screen.

    Returns once the dialog is gone. A refusal or an unconfirmed answer raises ModeError and sends nothing more."""
    current = await read_approval(pane, agent)
    if current is None or current.id != approval_id:
        raise ModeError("That request is no longer on the screen. It may have been answered in the terminal.")
    choice = next((item for item in current.choices if str(item.number) == choice_id), None)
    if choice is None:
        raise ModeError("That choice is not offered by this request.", 400)
    if note is not None and not (choice.kind == "deny" and current.note):
        raise ModeError("This request does not take a note.", 400)
    if not still_allowed():
        raise ModeError("Input control changed. Take input again and retry.", 403)
    if note is None:
        await pane.keys(str(choice.number))
    else:
        await decline_with_note(pane, agent, current, choice, note, timing)
    after = await agent_mode.until(pane, lambda raw: detect(agent, raw),
                                   lambda value: value is None or value.id != approval_id, timing,
                                   deadline=timing.redraw * 2)
    if after is not None and after.id == approval_id:
        raise ModeError(f"{'Claude Code' if agent == 'claude' else 'Codex'} did not take the answer. "
                        "The request is still open: check the terminal.", 504)


async def decline_with_note(pane, agent, current, choice, note, timing):
    """Claude Code: move to the denial, press Tab to amend it, type the note and confirm."""
    selected = next((item.number for item in current.choices if item.selected), None)
    if agent != "claude" or selected is None:
        raise ModeError("This request does not take a note.", 400)
    steps = choice.number - selected
    if steps:
        await pane.keys(*(["Down"] * steps if steps > 0 else ["Up"] * -steps))
    await pane.keys("Tab")
    await asyncio.sleep(timing.settle)
    opened = await read_approval(pane, agent)
    if opened is None or opened.id != current.id or not any(
            item.selected and item.number == choice.number for item in opened.choices):
        raise ModeError("Claude Code did not open the note field. Check the terminal.", 504)
    await pane.text(note)
    await asyncio.sleep(timing.settle)
    await pane.keys("Enter")
