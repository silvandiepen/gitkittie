"""Finding and answering the questions Codex asks while it keeps working: captured screens, key sequences, a fake pane."""

import asyncio
import json
from pathlib import Path

import pytest

import agent_question
from agent_mode import ModeError, Timing

FAST = Timing(settle=0, redraw=0.05, poll=0.002)
FIXTURES = Path(__file__).parent / "fixtures" / "questions"


def run(coroutine):
    return asyncio.run(coroutine)


def screen(name):
    """A screen captured from Codex 0.173.0 with `tmux capture-pane -p` (paths and account details sanitised)."""
    return (FIXTURES / name).read_text(encoding="utf-8")


def detect(name):
    return agent_question.detect("codex", screen(name))


class ScriptedPane:
    """A pane that shows `screens[step]` and moves to the next screen after every key or text call."""

    def __init__(self, screens):
        self.screens, self.step, self.sent = list(screens), 0, []

    async def screen(self):
        return self.screens[self.step]

    async def keys(self, *names):
        self.sent.append(("keys", names))
        self.step = min(self.step + 1, len(self.screens) - 1)

    async def text(self, value):
        self.sent.append(("text", value))
        self.step = min(self.step + 1, len(self.screens) - 1)


def test_the_closed_strip_announces_how_many_questions_wait():
    pending = detect("codex-closed.txt")
    assert (pending.agent, pending.panel, pending.count, pending.questions) == ("codex", "closed", 2, ())
    assert pending.payload()["questions"] == [] and len(pending.id) == 16


def test_the_open_panel_gives_the_question_its_options_and_the_other_row():
    pending = detect("codex-open-choice.txt")
    assert (pending.panel, pending.count, pending.position, pending.selected, pending.rows) == ("open", 2, 1, 1, 4)
    [question] = pending.questions
    assert (question.text, question.options, question.allows_text) == ("Pick a colour", ("Red", "Green", "Blue"), True)
    assert detect("codex-open-choice-green.txt").selected == 2
    assert detect("codex-open-choice-green.txt").id == pending.id  # moving the cursor is not another question


def test_a_single_question_and_a_text_question():
    single = detect("codex-open-single.txt")
    assert (single.count, single.position, single.questions[0].options) == (1, None, ("Staging", "Production"))
    text = detect("codex-open-text.txt")
    [question] = text.questions
    assert (question.text, question.options, question.allows_text, text.rows) == ("Your name?", (), True, 0)
    assert detect("codex-open-text-typed.txt").last == "Bob"


def test_no_questions_when_nothing_is_pending_or_the_agent_is_another():
    assert detect("codex-idle.txt") is None
    assert agent_question.detect("claude", screen("codex-closed.txt")) is None
    assert agent_question.detect("codex", "") is None
    # The same words in the agent's output, outside the queued strip, are not a request.
    assert agent_question.detect("codex", "? 2 questions · 3s\n  ⇧← to answer\n› Ask Codex to do anything") is None


def test_a_wrapped_question_is_joined():
    wrapped = screen("codex-open-single.txt").replace(
        "  Deploy where?", "  Which environment should the release go to first, given that\n  production is frozen?")
    assert agent_question.detect("codex", wrapped).questions[0].text == (
        "Which environment should the release go to first, given that production is frozen?")


def rollout(tmp_path, *calls):
    path = tmp_path / "rollout.jsonl"
    rows = [{"type": "session_meta", "payload": {"id": "x"}}]
    for questions in calls:
        rows.append({"type": "response_item", "payload": {"type": "function_call", "name": "request_user_input_async",
                                                          "arguments": json.dumps({"questions": questions}), "call_id": "c"}})
        rows.append({"type": "event_msg", "payload": {"type": "item_completed"}})
    path.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
    return path


def test_the_transcript_names_the_whole_batch_while_the_panel_is_closed(tmp_path):
    path = rollout(tmp_path, [{"title": "Old?", "options": ["a", "b"]}],
                   [{"title": "Pick a colour", "options": ["Red", "Green", "Blue"]}, {"title": "Your name?"}])
    pending = agent_question.with_rollout(detect("codex-closed.txt"), path)
    assert [(q.text, q.options, q.allows_text) for q in pending.questions] == [
        ("Pick a colour", ("Red", "Green", "Blue"), True), ("Your name?", (), True)]
    assert pending.id != detect("codex-closed.txt").id
    # A batch of another size is not the one on screen.
    assert agent_question.with_rollout(detect("codex-closed.txt"), rollout(tmp_path, [{"title": "Old?"}])).questions == ()
    assert agent_question.with_rollout(detect("codex-closed.txt"), tmp_path / "missing.jsonl").questions == ()
    assert agent_question.with_rollout(detect("codex-open-choice.txt"), path).panel == "open"


def test_a_garbled_transcript_is_ignored(tmp_path):
    path = tmp_path / "r.jsonl"
    path.write_text('{"payload": {"type": "function_call", "name": "request_user_input_async", "arguments": "{nope"}}\nnot json\n')
    assert agent_question.rollout_batch(path) is None


def test_open_sends_shift_left_and_waits_for_the_panel():
    pane = ScriptedPane([screen("codex-closed.txt"), screen("codex-open-choice.txt")])
    run(agent_question.answer(pane, "codex", detect("codex-closed.txt").id, "open", None, None, FAST))
    assert pane.sent == [("text", "\x1b[1;2D")]


def test_open_that_codex_ignores_is_an_error():
    pane = ScriptedPane([screen("codex-closed.txt")])
    with pytest.raises(ModeError) as error:
        run(agent_question.answer(pane, "codex", detect("codex-closed.txt").id, "open", None, None, FAST))
    assert error.value.status == 504


def test_close_sends_shift_right():
    pane = ScriptedPane([screen("codex-open-choice.txt"), screen("codex-closed.txt")])
    run(agent_question.answer(pane, "codex", detect("codex-open-choice.txt").id, "close", None, None, FAST))
    assert pane.sent == [("text", "\x1b[1;2C")]


def test_choosing_an_option_moves_the_cursor_and_presses_enter():
    open_id = detect("codex-open-choice.txt").id
    pane = ScriptedPane([screen("codex-open-choice.txt"), screen("codex-open-choice-green.txt"), screen("codex-open-text.txt")])
    run(agent_question.answer(pane, "codex", open_id, "answer", 2, None, FAST))
    assert pane.sent == [("keys", ("Down",)), ("keys", ("Enter",))]


def test_choosing_the_option_under_the_cursor_only_presses_enter():
    pane = ScriptedPane([screen("codex-open-choice.txt"), screen("codex-open-text.txt")])
    run(agent_question.answer(pane, "codex", detect("codex-open-choice.txt").id, "answer", 1, None, FAST))
    assert pane.sent == [("keys", ("Enter",))]


def test_the_last_answer_closes_the_panel():
    pane = ScriptedPane([screen("codex-open-text.txt"), screen("codex-open-text-typed.txt"), screen("codex-idle.txt")])
    run(agent_question.answer(pane, "codex", detect("codex-open-text.txt").id, "answer", None, "Bob", FAST))
    assert pane.sent == [("text", "Bob"), ("keys", ("Enter",))]


def test_typing_into_other_moves_to_the_other_row_types_and_submits():
    pane = ScriptedPane([screen("codex-open-choice.txt"), screen("codex-open-choice-other.txt"),
                         screen("codex-open-choice-typed.txt"), screen("codex-open-text.txt")])
    run(agent_question.answer(pane, "codex", detect("codex-open-choice.txt").id, "answer", None, "Teal", FAST))
    assert pane.sent == [("keys", ("Down", "Down", "Down")), ("text", "Teal"), ("keys", ("Enter",))]


def test_skip_sends_ctrl_right_bracket():
    pane = ScriptedPane([screen("codex-open-single.txt"), screen("codex-idle.txt")])
    run(agent_question.answer(pane, "codex", detect("codex-open-single.txt").id, "skip", None, None, FAST))
    assert pane.sent == [("keys", ("C-]",))]


@pytest.mark.parametrize("name,action,choice,text", [
    ("codex-idle.txt", "answer", 1, None),                  # nothing on screen
    ("codex-open-single.txt", "answer", 1, None),           # another question than the one the user saw
    ("codex-open-choice.txt", "answer", 4, None),           # the Other row is typed into, never chosen by number
    ("codex-open-choice.txt", "answer", 0, None),
    ("codex-open-choice.txt", "answer", True, None),
    ("codex-open-choice.txt", "answer", 1, "both"),
    ("codex-open-choice.txt", "answer", None, None),
    ("codex-open-choice.txt", "answer", None, "bad\x07"),
    ("codex-open-choice.txt", "bogus", None, None),
    ("codex-closed.txt", "answer", 1, None),                # answer before the panel is open
    ("codex-open-choice.txt", "open", None, None),          # already open
])
def test_nothing_is_sent_when_the_screen_or_request_does_not_match(name, action, choice, text):
    shown = detect("codex-open-choice.txt").id
    pane = ScriptedPane([screen(name)])
    with pytest.raises(ModeError) as error:
        run(agent_question.answer(pane, "codex", shown, action, choice, text, FAST))
    assert pane.sent == [] and error.value.status in (400, 409)


def test_a_question_that_takes_no_text_refuses_it():
    options_only = screen("codex-open-single.txt").replace("    3. Other", "    3. Local")
    pane = ScriptedPane([options_only])
    with pytest.raises(ModeError) as error:
        run(agent_question.answer(pane, "codex", agent_question.detect("codex", options_only).id, "answer", None, "x", FAST))
    assert error.value.status == 400 and pane.sent == []


def test_losing_input_control_sends_nothing():
    pane = ScriptedPane([screen("codex-open-choice.txt")])
    with pytest.raises(ModeError) as error:
        run(agent_question.answer(pane, "codex", detect("codex-open-choice.txt").id, "answer", 2, None, FAST,
                                  still_allowed=lambda: False))
    assert error.value.status == 403 and pane.sent == []


def test_an_answer_codex_did_not_take_is_an_error_not_a_success():
    pane = ScriptedPane([screen("codex-open-single.txt")])
    with pytest.raises(ModeError, match="still open") as error:
        run(agent_question.answer(pane, "codex", detect("codex-open-single.txt").id, "answer", 1, None, FAST))
    assert error.value.status == 504


def test_a_cursor_that_never_moved_stops_before_enter():
    pane = ScriptedPane([screen("codex-open-choice.txt")])
    with pytest.raises(ModeError, match="did not move"):
        run(agent_question.answer(pane, "codex", detect("codex-open-choice.txt").id, "answer", 3, None, FAST))
    assert ("keys", ("Enter",)) not in pane.sent


def test_answer_text_is_checked():
    assert agent_question.clean_text("  Dev   box\n") == "Dev box"
    for bad in ("", "  ", "x" * 501, "bell\x07", 5, None):
        with pytest.raises(ModeError):
            agent_question.clean_text(bad)


# A script that draws Codex's question screens and reacts to the keys the host sends, run in a real tmux server.
FAKE_CODEX = '''
import os, sys, tty
shots = {name: open(os.path.join(sys.argv[1], name + ".txt"), encoding="utf-8").read().rstrip("\\n").split("\\n")
         for name in ("codex-closed", "codex-open-choice", "codex-open-choice-green", "codex-open-text", "codex-open-text-typed", "codex-idle")}
tty.setraw(0)
def draw(name, text=None):
    lines = shots[name]
    if text is not None:
        lines = [line.replace("Bob", text) for line in lines]
    sys.stdout.write("\\x1b[2J\\x1b[H" + "\\r\\n".join(lines))
    sys.stdout.flush()
state, typed = "closed", ""
draw("codex-closed")
while True:
    data = os.read(0, 64).decode()
    if data == "\\x1b[1;2D" and state == "closed":
        state = "choice"; draw("codex-open-choice")
    elif data == "\\x1b[1;2C" and state != "closed":
        state = "closed"; draw("codex-closed")
    elif data.startswith("\\x1b[B") and state == "choice":
        state = "green"; draw("codex-open-choice-green")
    elif data == "\\r" and state in ("choice", "green"):
        chosen = "green" if state == "green" else "red"
        state = "text"; draw("codex-open-text")
    elif state == "text" and data == "\\r":
        state = "idle"; draw("codex-idle")
    elif state == "text" and data.isprintable():
        typed += data; draw("codex-open-text-typed", typed)
'''
