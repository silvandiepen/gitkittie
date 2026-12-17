"""Find and answer the questions Codex has asked while it keeps working (`request_user_input_async`).

Codex 0.173 does not interrupt the turn for these. It lists them in the "Queued follow-up inputs" strip above the
prompt (`? 2 questions · 3s` / `⇧← to answer`). Shift+Left opens a question panel that replaces the prompt: one
question at a time, numbered options plus an "Other" row that takes typed text, or a plain text field when the
question has no options. Enter submits the current question and shows the next one; Ctrl+] skips it; Shift+Right
goes back to the prompt. Shift+Left is not on a phone keyboard, so the host does it.

The truth is the agent's screen: a panel counts only while it is on the captured screen, and keys are sent only
after the same panel (the same id) was read again immediately before them. The Codex rollout transcript records the
whole batch of questions, so while the panel is still closed it supplies the question texts and options (only when
its newest question call has as many questions as the screen announces). A question leaves this module as an id, its
text, its options and whether it takes typed text; never as raw screen text beyond that.
"""

import hashlib
import json
import re
from pathlib import Path
from typing import NamedTuple

import agent_mode
from agent_mode import ModeError, plain

HEADER = re.compile(r"^•\s+Queued follow-up inputs$")
COLLAPSED = re.compile(r"^\?\s+(?P<count>\d+)\s+questions?(?:\s+·\s+\S+)?$")
COLLAPSED_HINT = re.compile(r"^⇧←\s+to answer$")
POSITION = re.compile(r"^(?P<index>\d+)\s+of\s+(?P<total>\d+)$")
OPTION_ROW = re.compile(r"^(?P<lead>\s*(?:[›>]\s+)?)(?P<number>\d{1,2})\.\s+(?P<label>\S.*)$")
FOOTER = re.compile(r"^enter submit\b")
PLACEHOLDER = "Type your answer"
OTHER = "other"
SHIFT_LEFT = "\x1b[1;2D"
SHIFT_RIGHT = "\x1b[1;2C"
LARGEST_TEXT = 500
LARGEST_QUESTION = 600
LARGEST_OPTION = 200
LARGEST_QUESTIONS = 12
ROLLOUT_TAIL = 600_000
ACTIONS = ("open", "close", "answer", "skip")


class Question(NamedTuple):
    id: str
    text: str
    options: tuple
    allows_text: bool


class Pending(NamedTuple):
    id: str
    agent: str
    panel: str  # "closed" while only the strip shows, "open" while the question panel does
    count: int  # how many questions Codex says are waiting (the panel's "1 of 2" total when it is open)
    position: int | None  # the open panel's question number
    questions: tuple  # open: the one question on screen; closed: the batch from the transcript, when it is known
    selected: int | None = None  # open, with options: the 1-based row the cursor is on (the "Other" row included)
    rows: int = 0  # open: how many numbered rows are shown
    last: str = ""  # open: the last row's label, or the text field's content: what typed text shows up in

    def payload(self):
        return {"id": self.id, "agent": self.agent, "panel": self.panel, "count": self.count,
                "position": self.position,
                "questions": [{"id": question.id, "text": question.text, "options": list(question.options),
                               "allows_text": question.allows_text} for question in self.questions]}


def clip(text, limit):
    text = " ".join(text.split())
    return text if len(text) <= limit else text[:limit - 1].rstrip() + "…"


def squeeze(text):
    return "".join(text.split())


def question_id(text, options):
    body = "\n".join([squeeze(text), *(squeeze(option) for option in options)])
    return hashlib.sha256(body.encode()).hexdigest()[:16]


def pending_id(agent, panel, count, questions):
    body = f"{agent}\n{panel}\n{count}\n" + "\n".join(question.id for question in questions)
    return hashlib.sha256(body.encode()).hexdigest()[:16]


def strip_region(lines):
    """The lines under the last "Queued follow-up inputs" heading, without trailing blank lines, or None."""
    header = next((index for index in range(len(lines) - 1, -1, -1) if HEADER.match(lines[index].strip())), None)
    if header is None:
        return None
    region = lines[header + 1:]
    while region and not region[-1].strip():
        region.pop()
    return region


def collapsed(region):
    """The announced count when the strip holds `? N questions` and `⇧← to answer`, else None."""
    rows = [line.strip() for line in region]
    for index, line in enumerate(rows):
        found = COLLAPSED.match(line)
        if found and index + 1 < len(rows) and COLLAPSED_HINT.match(rows[index + 1]):
            return int(found["count"])
    return None


def open_panel(region):
    """The question panel at the end of the strip as (position, total, text, option rows, selected, typed), or None.

    The panel is the strip's last block and ends with the `enter submit ...` hint, which is the last line on the screen."""
    if not region or not FOOTER.match(region[-1].strip()):
        return None
    body = [line for line in region[:-1]]
    while body and not body[-1].strip():
        body.pop()
    if not body:
        return None
    position = total = None
    found = POSITION.match(body[0].strip())
    if found:
        position, total = int(found["index"]), int(found["total"])
        body = body[1:]
    first = next((index for index, line in enumerate(body) if OPTION_ROW.match(line)), None)
    if first is None:
        # A plain text question: the question, then the answer field (the placeholder until something is typed).
        lines = [line.strip() for line in body if line.strip()]
        if not lines:
            return None
        field = lines[-1]
        text = " ".join(lines[:-1])
        return position, total, text, [], None, "" if field == PLACEHOLDER else field
    text = " ".join(line.strip() for line in body[:first] if line.strip())
    rows, column = [], None
    for line in body[first:]:
        row = OPTION_ROW.match(line)
        if row:
            number = int(row["number"])
            if column is None:
                column = len(row["lead"])
            elif len(row["lead"]) != column or number != len(rows) + 1:
                return None
            rows.append([number, row["label"].strip(), "›" in row["lead"] or ">" in row["lead"]])
        elif rows and line.strip() and len(line) - len(line.lstrip()) > column:
            rows[-1][1] += " " + line.strip()
        elif line.strip():
            return None
    if len(rows) < 1 or sum(row[2] for row in rows) != 1:
        return None
    selected = next(row[0] for row in rows if row[2])
    return position, total, text, [(row[0], row[1]) for row in rows], selected, None


def codex_pending(lines):
    region = strip_region(lines)
    if region is None:
        return None
    panel = open_panel(region)
    if panel is not None:
        position, total, text, rows, selected, typed = panel
        # A last row named Other takes typed text; Codex adds it to every question that has options.
        other = bool(rows) and rows[-1][1].lower() == OTHER
        options = tuple(clip(label, LARGEST_OPTION) for _, label in (rows[:-1] if other else rows))
        question = Question(question_id(text, options), clip(text, LARGEST_QUESTION), options, other or not rows)
        count = total or 1
        last = rows[-1][1] if rows else typed or ""
        return Pending(pending_id("codex", "open", count, (question,)), "codex", "open", count, position,
                       (question,), selected, len(rows), last)
    count = collapsed(region)
    if count is None:
        return None
    return Pending(pending_id("codex", "closed", count, ()), "codex", "closed", count, None, ())


def detect(agent, raw):
    """The questions `agent` has pending on this captured screen, or None. Only Codex asks this way."""
    if agent != "codex" or not raw:
        return None
    lines = [plain(line).rstrip() for line in raw.splitlines()]
    while lines and not lines[-1].strip():
        lines.pop()
    return codex_pending(lines) if lines else None


# ---- The transcript's view of the batch ----------------------------------------------------------------

def rollout_batch(path):
    """The questions of the newest `request_user_input_async` call in the rollout, as a list of (text, options)."""
    try:
        with open(path, "rb") as handle:
            handle.seek(0, 2)
            size = handle.tell()
            handle.seek(max(0, size - ROLLOUT_TAIL))
            data = handle.read().decode("utf-8", errors="replace")
    except OSError:
        return None
    lines = data.splitlines()
    if size > ROLLOUT_TAIL:
        lines = lines[1:]
    for line in reversed(lines):
        if "request_user_input" not in line:
            continue
        try:
            record = json.loads(line)
            payload = record["payload"]
            if payload.get("type") != "function_call" or not str(payload.get("name", "")).startswith("request_user_input"):
                continue
            asked = json.loads(payload["arguments"])["questions"]
        except (ValueError, KeyError, TypeError):
            continue
        batch = []
        for item in asked if isinstance(asked, list) else []:
            if not isinstance(item, dict):
                return None
            text = item.get("title") or item.get("question")
            options = item.get("options") or []
            if not isinstance(text, str) or not text.strip() or not isinstance(options, list):
                return None
            labels = [option if isinstance(option, str) else option.get("label") if isinstance(option, dict) else None
                      for option in options]
            if not all(isinstance(label, str) and label.strip() for label in labels):
                return None
            batch.append((text, labels))
        return batch[:LARGEST_QUESTIONS] if batch else None
    return None


def with_rollout(pending, path):
    """A closed strip's pending questions with the batch read from the transcript, when it is the batch on screen."""
    if pending is None or pending.panel != "closed" or path is None:
        return pending
    batch = rollout_batch(path)
    if not batch or len(batch) != pending.count:
        return pending
    questions = tuple(Question(question_id(text, options), clip(text, LARGEST_QUESTION),
                               tuple(clip(option, LARGEST_OPTION) for option in options), True)
                      for text, options in batch)
    return pending._replace(id=pending_id("codex", "closed", pending.count, questions), questions=questions)


# ---- Answering ------------------------------------------------------------------------------------------

def clean_text(value):
    if not isinstance(value, str):
        raise ModeError("The answer must be text.", 400)
    text = " ".join(value.split())
    if not text or len(text) > LARGEST_TEXT or not text.isprintable():
        raise ModeError(f"Write an answer of up to {LARGEST_TEXT} characters.", 400)
    return text


async def read_pending(pane, agent):
    return detect(agent, await pane.screen())


def gone_or_changed(before):
    return lambda value: value is None or (value.id, value.position) != (before.id, before.position)


async def settle(pane, agent, before, timing):
    return await agent_mode.until(pane, lambda raw: detect(agent, raw), gone_or_changed(before), timing,
                                  deadline=timing.redraw * 2)


async def answer(pane, agent, pending_id_, action, choice, text, timing=agent_mode.Timing(), *,
                 still_allowed=lambda: True):
    """Do `action` on the questions `pending_id_`, only while exactly that state is on screen.

    open: Shift+Left, until the panel shows. close: Shift+Right, until the strip shows. skip: Ctrl+], until the
    question is gone or the next one shows. answer: pick option `choice` (1-based among the question's options) or
    type `text` (into the "Other" row or the text field), press Enter, until the next question or none shows.
    Anything the agent did not confirm raises ModeError and sends nothing more."""
    name = "Codex"
    current = await read_pending(pane, agent)
    if current is None or current.id != pending_id_:
        raise ModeError("Those questions are no longer on the screen. They may have been answered in the terminal.")
    if action not in ACTIONS:
        raise ModeError("Unknown action.", 400)
    if action == "open":
        if current.panel != "closed":
            raise ModeError("The questions are already open.")
        if not still_allowed():
            raise ModeError("Input control changed. Take input again and retry.", 403)
        await pane.text(SHIFT_LEFT)
        after = await agent_mode.until(pane, lambda raw: detect(agent, raw), lambda value: value is not None and
                                       value.panel == "open", timing)
        if after is None or after.panel != "open":
            raise ModeError(f"{name} did not open its questions. Check the terminal.", 504)
        return
    if current.panel != "open":
        raise ModeError("Open the questions first.")
    question = current.questions[0]
    if action == "close":
        if not still_allowed():
            raise ModeError("Input control changed. Take input again and retry.", 403)
        await pane.text(SHIFT_RIGHT)
        after = await agent_mode.until(pane, lambda raw: detect(agent, raw), lambda value: value is None or
                                       value.panel == "closed", timing)
        if after is not None and after.panel == "open":
            raise ModeError(f"{name} did not close its questions. Check the terminal.", 504)
        return
    if action == "skip":
        if not still_allowed():
            raise ModeError("Input control changed. Take input again and retry.", 403)
        await pane.keys("C-]")
    else:
        await send_answer(pane, agent, current, question, choice, text, timing, still_allowed)
    after = await settle(pane, agent, current, timing)
    if after is not None and (after.id, after.position) == (current.id, current.position):
        raise ModeError(f"{name} did not take the answer. The question is still open: check the terminal.", 504)


async def send_answer(pane, agent, current, question, choice, text, timing, still_allowed):
    options = len(question.options)
    if (choice is None) == (text is None):
        raise ModeError("Choose one of the options or write an answer.", 400)
    if choice is not None:
        if not isinstance(choice, int) or isinstance(choice, bool) or not 1 <= choice <= options:
            raise ModeError("That option is not offered by this question.", 400)
        target = choice
    else:
        text = clean_text(text)
        if not question.allows_text:
            raise ModeError("This question does not take typed text.", 400)
        target = current.rows if options else None  # the "Other" row is the last one
    if not still_allowed():
        raise ModeError("Input control changed. Take input again and retry.", 403)
    if target is not None and current.selected is not None:
        steps = target - current.selected
        if steps:
            await pane.keys(*(["Down"] * steps if steps > 0 else ["Up"] * -steps))
            reached = await agent_mode.until(
                pane, lambda raw: detect(agent, raw),
                lambda value: value is not None and value.panel == "open" and value.id == current.id
                and value.selected == target, timing)
            if reached is None or reached.id != current.id or reached.selected != target:
                raise ModeError("Codex did not move to that option. Check the terminal.", 504)
    if text is not None:
        await pane.text(text)
        shown = squeeze(text)[:20]
        typed = await agent_mode.until(
            pane, lambda raw: detect(agent, raw),
            lambda value: value is not None and value.panel == "open" and value.rows == current.rows
            and shown in squeeze(value.last), timing)
        if typed is None or typed.panel != "open" or shown not in squeeze(typed.last):
            raise ModeError("Codex did not take the typed answer. Check the terminal.", 504)
    await pane.keys("Enter")
