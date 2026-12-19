"""Finding and answering an agent's permission request: realistic captured screens, key sequences, a real tmux pane."""

import asyncio
import json
import shutil
import subprocess
import sys
import tempfile
import textwrap
import time
from pathlib import Path

import pytest

import agent_approval
import agent_mode
from agent_mode import ModeError, Timing

FAST = Timing(settle=0, redraw=0.05, poll=0.002)
FIXTURES = Path(__file__).parent / "fixtures" / "approvals"


def run(coroutine):
    return asyncio.run(coroutine)


def screen(name):
    """A screen captured from the real agents with `tmux capture-pane -p -e` (Claude Code 2.1.337, Codex 0.173.0)."""
    return (FIXTURES / name).read_text(encoding="utf-8")


def kinds(approval):
    return [(choice.number, choice.kind) for choice in approval.choices]


def test_claude_bash_command_from_a_real_screen():
    approval = agent_approval.detect("claude", screen("claude-bash.txt"))
    assert (approval.agent, approval.tool) == ("claude", "Bash")
    assert approval.summary == "Create out directory and write hello to out/a.txt"
    assert approval.detail == "mkdir -p out && echo hello > out/a.txt"
    # Option 3 switches the agent to auto mode: a different decision, so it is never offered.
    assert kinds(approval) == [(1, "allow"), (2, "allow_always"), (4, "deny")]
    assert approval.choices[1].label.startswith("Yes, and don't ask again for mkdir -p out and echo hello *")
    assert approval.note is True
    assert len(approval.id) == 16


def test_claude_edit_and_write_from_real_screens():
    edit = agent_approval.detect("claude", screen("claude-edit.txt"))
    assert (edit.tool, edit.summary) == ("Edit", "note.txt")
    assert "-world" in edit.detail and "+there" in edit.detail
    assert kinds(edit) == [(1, "allow"), (2, "allow_always"), (3, "deny")]
    assert edit.choices[1].label.endswith("for this session")
    write = agent_approval.detect("claude", screen("claude-write.txt"))
    assert (write.tool, write.summary, write.detail) == ("Write", "w.txt", "1 hi")
    assert write.id != edit.id


def test_claude_web_fetch_without_a_note_option():
    approval = agent_approval.detect("claude", screen("claude-webfetch.txt"))
    assert approval.tool == "WebFetch"
    assert approval.summary == "Claude wants to fetch content from example.com"
    assert approval.detail.startswith("url: https://example.com/")
    assert kinds(approval) == [(1, "allow"), (2, "allow_always"), (3, "deny")]
    assert approval.choices[1].label == "Yes, and don't ask again for example.com"
    assert approval.choices[2].label == "No, and tell Claude what to do differently"
    # This dialog has no "Tab to amend": the denial cannot carry a note.
    assert approval.note is False


def test_codex_command_and_edit_from_real_screens():
    command = agent_approval.detect("codex", screen("codex-command.txt"))
    assert (command.agent, command.tool) == ("codex", "Bash")
    assert command.detail == "mkdir -p out2 && echo hi > out2/x.txt"
    assert command.summary == "Do you want to allow this command to create out2 and write hi to out2/x.txt?"
    assert kinds(command) == [(1, "allow"), (2, "allow_always"), (3, "deny")]
    assert command.choices[0].label == "Yes, proceed"
    assert command.choices[2].label == "No, and tell Codex what to do differently"
    assert command.note is False
    edit = agent_approval.detect("codex", screen("codex-edit.txt"))
    assert (edit.tool, edit.detail) == ("Edit", "/work/project/note.txt")
    assert edit.choices[1].label == "Yes, and don't ask again for these files"


def test_payload_shape():
    body = agent_approval.detect("claude", screen("claude-write.txt")).payload()
    assert set(body) == {"id", "agent", "tool", "summary", "detail", "choices", "note"}
    assert body["choices"][0] == {"id": "1", "label": "Yes", "kind": "allow"}
    json.dumps(body)


def test_each_agent_only_reads_its_own_prompt():
    assert agent_approval.detect("codex", screen("claude-bash.txt")) is None
    assert agent_approval.detect("claude", screen("codex-command.txt")) is None
    assert agent_approval.detect("gemini", screen("claude-bash.txt")) is None


def dialog(*options, question="Do you want to proceed?", head=("Bash command", "run it", "ls"), footer="Esc to cancel · Tab to amend"):
    lines = ["⏺ Bash(ls)", "─" * 100, f" {head[0]}", f" {head[1]}", "╌" * 100, f" {head[2]}", "╌" * 100, f" {question}"]
    lines += [f" {'❯ ' if index == 0 else '  '}{index + 1}. {label}" for index, label in enumerate(options)]
    return "\n".join([*lines, f" {footer}"] if footer else lines)


def test_a_long_multiline_command_is_kept_whole_but_clipped():
    body = "\n".join(f" echo {index}" for index in range(2000))
    screen_text = dialog("Yes", "No").replace(" ls\n", body + "\n")
    approval = agent_approval.detect("claude", screen_text)
    assert approval.tool == "Bash" and approval.detail.startswith("echo 0\necho 1")
    assert len(approval.detail) <= agent_approval.LARGEST_DETAIL and approval.detail.endswith("…")


def test_unknown_tool_headings_still_form_a_request():
    approval = agent_approval.detect("claude", dialog("Yes", "No", head=("Tool use", "Resolve a library", "context7 - resolve (MCP)(name: \"x\")")))
    assert approval.tool == "MCP" and approval.detail.startswith("context7")
    approval = agent_approval.detect("claude", dialog("Yes", "No", head=("Brand new thing", "what", "details")))
    assert approval.tool == "Tool"


def test_wrapped_option_labels_are_joined_and_codex_paths_are_rejoined():
    wrapped = dialog("Yes", "Yes, and don't ask again for ls commands in /a/long/\n      path/here", "No")
    approval = agent_approval.detect("claude", wrapped)
    assert approval.choices[1].label == "Yes, and don't ask again for ls commands in /a/long/ path/here"
    codex = screen("codex-edit.txt").replace("/work/project/note.txt", "/very/long/directory/na\n  me/note.txt")
    assert agent_approval.detect("codex", codex).detail == "/very/long/directory/name/note.txt"


@pytest.mark.parametrize("text", [
    "",
    "  nothing here",
    # Output that merely looks like a dialog: something follows it, so it is not at the bottom of the screen.
    dialog("Yes", "No") + "\n\n⏺ Done\n\n────\n❯ \n────\n  ⏸ manual mode on",
    # No selected row.
    dialog("Yes", "No").replace("❯ ", "  "),
    # Two selected rows.
    dialog("Yes", "No").replace("  2.", "❯ 2."),
    # A question with no allow and deny choice.
    dialog("Use this and all future servers", "Use this server once"),
    dialog("Yes", "Yes, and switch to auto mode"),
    # Two plain allows are ambiguous.
    dialog("Yes", "Yes, proceed", "No"),
    # The folder trust dialog is not a tool request.
    "Accessing workspace:\n /work\n Security guide\n ❯ No, exit\n   Yes, I trust this folder\n Enter to confirm · Esc to cancel",
    # Rows that skip a number.
    dialog("Yes", "No").replace("2. No", "3. No"),
])
def test_things_that_are_not_requests_are_ignored(text):
    assert agent_approval.detect("claude", text) is None


def test_codex_look_alikes_are_ignored():
    text = agent_mode.plain(screen("codex-command.txt"))
    assert agent_approval.detect("codex", text.replace("Press enter to confirm or esc to cancel", "ready")) is None
    assert agent_approval.detect("codex", text + "\n› Ask Codex to do anything") is None
    assert agent_approval.detect("codex", text.replace("Would you like to run the following command?", "Would you like to dance?")) is None


def test_the_id_follows_the_request_not_the_cursor_or_the_note_being_typed():
    base = agent_mode.plain(screen("claude-bash.txt"))
    first = agent_approval.detect("claude", base)
    # The cursor moves to the denial and its row changes while a note is typed; footer loses "Tab to amend".
    moved = base.replace("❯ 1. Yes", "  1. Yes").replace("   4. No", " ❯ 4. No, use ls instead").replace(
        "Esc to cancel · Tab to amend · ctrl+x r", "Esc to cancel · ctrl+x r")
    again = agent_approval.detect("claude", moved)
    assert again is not None and again.id == first.id and again.note is False
    other = agent_approval.detect("claude", base.replace("mkdir -p out &&", "rm -rf out &&"))
    assert other.id != first.id


HOOK = {"hook_event_name": "PermissionRequest", "session_id": "s1", "tool_name": "Bash",
        "tool_input": {"command": "mkdir -p out && echo hello > out/a.txt", "description": "Make it"}}


def test_a_permission_request_hook_describes_the_request_and_clears_when_the_turn_moves_on():
    from report_codex_activity import update
    state = update(None, HOOK, None, agent="claude")
    assert state["approval"]["tool"] == "Bash" and state["approval"]["detail"].startswith("mkdir -p out")
    assert isinstance(state["approval"]["timestamp"], int)
    for kind in ("Stop", "UserPromptSubmit", "StopFailure"):
        assert "approval" not in update(json.loads(json.dumps(state)), {**HOOK, "hook_event_name": kind, "prompt": "x"}, None, agent="claude")
    assert "approval" not in update(None, HOOK, None, agent="codex")
    assert "approval" not in update(state, {**HOOK, "tool_name": "bad name!"}, None, agent="claude")


def test_the_hook_is_installed_with_the_other_events_and_never_blocks():
    from report_codex_activity import AGENT_EVENTS, hook_settings
    assert "PermissionRequest" in AGENT_EVENTS["claude"] and "PermissionRequest" not in AGENT_EVENTS["codex"]
    group = hook_settings("claude", ["/x/report"], "tmux")["hooks"]["PermissionRequest"][0]
    assert "matcher" not in group and group["hooks"][0]["timeout"] <= 3


def test_hook_facts_improve_the_screen_only_when_they_agree():
    from report_codex_activity import update
    hook = update(None, {**HOOK, "tool_input": {"command": "mkdir -p out && echo hello > out/a.txt\nls"}}, None, agent="claude")["approval"]
    screen_approval = agent_approval.detect("claude", screen("claude-bash.txt"))
    better = agent_approval.with_hook(screen_approval, hook)
    assert better.detail.endswith("\nls") and better.id == screen_approval.id
    # A request for another command, another tool, or no hook at all leaves the screen's view alone.
    other = update(None, {**HOOK, "tool_input": {"command": "rm -rf /"}}, None, agent="claude")["approval"]
    assert agent_approval.with_hook(screen_approval, other) == screen_approval
    web = update(None, {**HOOK, "tool_name": "WebFetch", "tool_input": {"url": "https://example.com/"}}, None, agent="claude")["approval"]
    assert agent_approval.with_hook(screen_approval, web) == screen_approval
    assert agent_approval.with_hook(screen_approval, None) == screen_approval
    fetch = agent_approval.detect("claude", screen("claude-webfetch.txt"))
    assert agent_approval.with_hook(fetch, web).tool == "WebFetch"
    mcp = update(None, {**HOOK, "tool_name": "mcp__tasks__create_card", "tool_input": {"title": "x"}}, None, agent="claude")["approval"]
    assert mcp["tool"] == "MCP" and mcp["summary"] == "tasks · create_card"


def test_the_roster_carries_a_fresh_hook_request_only_for_claude():
    from report_codex_activity import update
    from terminal_host import agent_roster
    state = update(None, HOOK, None, agent="claude")
    roster = agent_roster(json.dumps({**state, "timestamp": int(time.time())}), "claude")
    assert roster["hook_approval"]["tool"] == "Bash"
    old = {**state, "timestamp": int(time.time()), "approval": {**state["approval"], "timestamp": int(time.time()) - 7 * 3600}}
    assert "hook_approval" not in agent_roster(json.dumps(old), "claude")


class ScriptedPane:
    """A pane that shows `screens[step]` and moves to the next screen on each key call listed in `advance`."""

    def __init__(self, screens, advance=None):
        self.screens, self.step, self.sent = list(screens), 0, []
        self.advance = advance if advance is not None else {len(screens) - 1}

    async def screen(self):
        return self.screens[self.step]

    async def keys(self, *names):
        self.sent.append(("keys", names))
        self.step = min(self.step + 1, len(self.screens) - 1)

    async def text(self, value):
        self.sent.append(("text", value))


IDLE = "─" * 100 + "\n❯ \n" + "─" * 100 + "\n  ⏸ manual mode on"


def bash_id():
    return agent_approval.detect("claude", screen("claude-bash.txt")).id


def test_claude_allow_sends_one_digit_and_waits_for_the_dialog_to_go():
    pane = ScriptedPane([screen("claude-bash.txt"), IDLE])
    run(agent_approval.answer(pane, "claude", bash_id(), "1", None, FAST))
    assert pane.sent == [("keys", ("1",))]


def test_claude_always_allow_and_deny_use_their_own_numbers():
    for choice in ("2", "4"):
        pane = ScriptedPane([screen("claude-bash.txt"), IDLE])
        run(agent_approval.answer(pane, "claude", bash_id(), choice, None, FAST))
        assert pane.sent == [("keys", (choice,))]


def test_codex_digits():
    request = agent_approval.detect("codex", screen("codex-command.txt"))
    for choice in ("1", "2", "3"):
        pane = ScriptedPane([screen("codex-command.txt"), IDLE])
        run(agent_approval.answer(pane, "codex", request.id, choice, None, FAST))
        assert pane.sent == [("keys", (choice,))]


def test_claude_decline_with_a_note_moves_amends_types_and_confirms():
    base = agent_mode.plain(screen("claude-bash.txt"))
    amending = base.replace("❯ 1. Yes", "  1. Yes").replace("   4. No", " ❯ 4. No, and tell Claude what to do differently").replace(
        "Esc to cancel · Tab to amend · ctrl+x r", "Esc to cancel · ctrl+x r")
    # screens: before the keys, after Down*3, after Tab (the note field), after Enter (gone).
    pane = ScriptedPane([base, base, amending, IDLE])
    run(agent_approval.answer(pane, "claude", bash_id(), "4", "use ls instead", FAST))
    assert pane.sent == [("keys", ("Down", "Down", "Down")), ("keys", ("Tab",)), ("text", "use ls instead"), ("keys", ("Enter",))]


def test_a_note_is_refused_where_the_dialog_does_not_take_one():
    for agent, name, choice in (("claude", "claude-webfetch.txt", "3"), ("codex", "codex-command.txt", "3"), ("claude", "claude-bash.txt", "1")):
        pane = ScriptedPane([screen(name)])
        request = agent_approval.detect(agent, screen(name))
        with pytest.raises(ModeError) as error:
            run(agent_approval.answer(pane, agent, request.id, choice, "note", FAST))
        assert error.value.status == 400 and pane.sent == []


def test_a_note_that_never_opened_is_reported_and_nothing_is_typed():
    base = agent_mode.plain(screen("claude-bash.txt"))
    pane = ScriptedPane([base, base, base])
    with pytest.raises(ModeError, match="did not open the note field"):
        run(agent_approval.answer(pane, "claude", bash_id(), "4", "x", FAST))
    assert all(kind != "text" for kind, _ in pane.sent)


@pytest.mark.parametrize("screens,choice", [
    ([IDLE], "1"),                                                          # nothing on screen
    ([screen("claude-edit.txt")], "1"),                                     # another request than the one shown to the user
    ([screen("claude-bash.txt").replace("Do you want to proceed?", "Do you want to continue?")], "1"),
    ([screen("claude-bash.txt")], "3"),                                     # a number that is not offered (auto mode switch)
    ([screen("claude-bash.txt")], "9"),
])
def test_nothing_is_sent_when_the_screen_does_not_match(screens, choice):
    pane = ScriptedPane(screens)
    with pytest.raises(ModeError) as error:
        run(agent_approval.answer(pane, "claude", bash_id(), choice, None, FAST))
    assert pane.sent == [] and error.value.status in (400, 409)


def test_losing_input_control_sends_nothing():
    pane = ScriptedPane([screen("claude-bash.txt")])
    with pytest.raises(ModeError) as error:
        run(agent_approval.answer(pane, "claude", bash_id(), "1", None, FAST, still_allowed=lambda: False))
    assert error.value.status == 403 and pane.sent == []


def test_an_answer_the_agent_did_not_take_is_an_error_not_a_success():
    pane = ScriptedPane([screen("claude-bash.txt")])
    with pytest.raises(ModeError, match="still open") as error:
        run(agent_approval.answer(pane, "claude", bash_id(), "1", None, FAST))
    assert error.value.status == 504


def test_note_text_is_checked():
    assert agent_approval.clean_note("  use   ls\ninstead ") == "use ls instead"
    for bad in ("", "   ", "x" * 501, "bell\x07", 5, None):
        with pytest.raises(ModeError):
            agent_approval.clean_note(bad)


# A real tmux server on a private socket running a script that draws a Claude Code dialog and reacts to keys like it does.
FAKE_CLAUDE = textwrap.dedent('''
    import os, sys, termios, tty
    shot = open(sys.argv[1], encoding="utf-8").read()
    import re
    plain = re.sub(r"\\x1b\\[[0-9;]*m", "", shot).rstrip("\\n").split("\\n")
    start = max(i for i, line in enumerate(plain) if "Do you want" in line) - 7
    dialog = plain[start:]
    tty.setraw(0)
    def draw(lines):
        sys.stdout.write("\\x1b[2J\\x1b[H" + "\\r\\n".join(lines))
        sys.stdout.flush()
    selected, note, typing = 0, "", False
    def render():
        rows = []
        for line in dialog:
            m = re.match(r"^(\\s*)(?:❯ )?(\\d)\\. (.*)$", line)
            if m:
                number = int(m[2]) - 1
                label = m[3]
                if typing and number == selected:
                    label = "No, " + note
                rows.append(" " + ("❯ " if number == selected else "  ") + f"{m[2]}. " + label)
            elif typing and "Tab to amend" in line:
                rows.append(" Esc to cancel · ctrl+x r to report unwanted prompt")
            else:
                rows.append(line)
        draw(rows)
    render()
    while True:
        data = os.read(0, 64).decode()
        for ch in data:
            if typing and ch == "\\r":
                draw(["answered with note: " + note, "─" * 40, "❯ ", "─" * 40, "  ⏸ manual mode on"]); typing = None
            elif typing:
                note += ch
            elif typing is None:
                pass
            elif ch.isdigit():
                draw(["answered " + ch, "─" * 40, "❯ ", "─" * 40, "  ⏸ manual mode on"]); typing = None
            elif data.startswith("\\x1b[B"):
                selected = min(selected + 1, 3)
            elif ch == "\\t":
                typing = True
        if typing is not None:
            render()
''')


def real_pane(root, socket, name="fake"):
    from terminal_host import Tmux
    return agent_mode.TmuxPane(Tmux("tmux", {"s": str(socket)}, share_seconds=0), "s", name)


@pytest.mark.skipif(shutil.which("tmux") is None, reason="tmux is needed")
@pytest.mark.parametrize("fixture,choice,note,expected", [
    ("claude-bash.txt", "1", None, "answered 1"),
    ("claude-bash.txt", "2", None, "answered 2"),
    ("claude-bash.txt", "4", None, "answered 4"),
    ("claude-bash.txt", "4", "use ls instead", "answered with note: use ls instead"),
    ("claude-edit.txt", "3", None, "answered 3"),
])
def test_answering_against_a_real_tmux_pane(fixture, choice, note, expected):
    root = Path(tempfile.mkdtemp(prefix="gk-approval.", dir="/tmp"))
    socket, script = root / "t.sock", root / "agent.py"
    script.write_text(FAKE_CLAUDE)
    tmux = ["tmux", "-S", str(socket), "-f", "/dev/null"]
    try:
        subprocess.run([*tmux, "new-session", "-d", "-s", "fake", "-x", "120", "-y", "40", sys.executable, str(script),
                        str(FIXTURES / fixture)], check=True,
                       env={"PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "LANG": "en_US.UTF-8"})
        pane = real_pane(root, socket)
        deadline = time.monotonic() + 5
        while agent_approval.detect("claude", run(pane.screen())) is None and time.monotonic() < deadline:
            time.sleep(0.05)
        request = agent_approval.detect("claude", run(pane.screen()))
        assert request is not None
        run(agent_approval.answer(pane, "claude", request.id, choice, note, Timing(settle=0.1, redraw=3, poll=0.02)))
        assert expected in run(pane.screen())
    finally:
        subprocess.run([*tmux, "kill-server"], capture_output=True)
        shutil.rmtree(root, ignore_errors=True)


def test_hooks_without_the_optional_permission_event_still_count_as_installed(tmp_path):
    import agent_setup
    from report_codex_activity import hook_settings
    hooks = hook_settings("claude", ["/x/report_codex_activity.py"], "tmux")["hooks"]
    (tmp_path / "settings.json").write_text(json.dumps({"hooks": {k: v for k, v in hooks.items() if k != "PermissionRequest"}}))
    assert agent_setup.hooks_installed("claude", tmp_path, tmp_path) is True
    merged = agent_setup.merge_hooks(json.loads((tmp_path / "settings.json").read_text()), "tmux", ["/x/report_codex_activity.py"])
    assert "PermissionRequest" in merged["hooks"]


def test_a_real_claude_code_permission_request_payload():
    """Captured from Claude Code 2.1.337 with a PermissionRequest hook that wrote its stdin to a file."""
    from report_codex_activity import update
    event = {"session_id": "8bd3d9bb-61d4-4f53-9dc8-bcb1eb55c41d", "cwd": "/work/project", "prompt_id": "7cf5ce03",
             "permission_mode": "default", "effort": {"level": "medium"}, "hook_event_name": "PermissionRequest",
             "tool_name": "Bash",
             "tool_input": {"command": "mkdir -p out && echo hello > out/b.txt", "description": "Create out directory and write hello to out/b.txt"},
             "permission_suggestions": [{"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "mkdir -p out"}],
                                         "behavior": "allow", "destination": "localSettings"}]}
    state = update(None, event, None, agent="claude")
    assert state["approval"]["tool"] == "Bash" and state["approval"]["summary"].startswith("Create out directory")
    # Suggestions and the working folder are not kept.
    assert "permission_suggestions" not in json.dumps(state) and "/work/project" not in json.dumps(state)
