"""Reading and switching a running agent's permission mode and model, against fake and real panes."""

import asyncio
import shutil
import subprocess
import sys
import tempfile
import textwrap
import time
from pathlib import Path

import pytest

import agent_mode
from agent_mode import ModeError, Timing

FAST = Timing(settle=0, redraw=0.05, poll=0.002)
RULE = "─" * 120
PLACEHOLDER = '\x1b[39m❯ \x1b[2mTry "write a test for RootView.swift"\x1b[0m'


def claude_screen(footer, model="Opus 5.5 · 7d 71%", prompt=PLACEHOLDER, above="✻ Baked for 30m 13s · done 11:20 AM"):
    return "\n".join(["", above, "", RULE, prompt, RULE, f"  {model}", f"  {footer}"] if model else
                     ["", above, "", RULE, prompt, RULE, f"  {footer}"])


# Footers as Claude Code 2.1.337 prints them (captured from live sessions with tmux capture-pane).
CLAUDE_FOOTERS = {
    "manual": "⏸ manual mode on",
    "accept-edits": "⏵⏵ accept edits on (shift+tab to cycle)",
    "plan": "⏸ plan mode on (shift+tab to cycle)",
    "auto": "⏵⏵ auto mode on (shift+tab to cycle)",
    "bypass": "⏵⏵ bypass permissions on (shift+tab to cycle)",
}


@pytest.mark.parametrize("mode", CLAUDE_FOOTERS)
def test_claude_footer_modes(mode):
    view = agent_mode.claude_view(claude_screen(CLAUDE_FOOTERS[mode]))
    assert view.permission == mode
    assert view.model == "opus" and view.model_label == "Opus 5.5"
    assert view.running is False and view.prompt_empty is True


def test_claude_footer_with_background_tasks_and_agents_panel():
    screen = claude_screen("⏵⏵ auto mode on · 7 background tasks · ↓ to manage") + \
        "\n\n  ⏺ main\n  ◯ general-purpose 1h 5m 54s · ↓ 240.8k to…"
    view = agent_mode.claude_view(screen)
    assert (view.permission, view.model) == ("auto", "opus")


def test_claude_older_footer_without_model_line_and_default_mode():
    view = agent_mode.claude_view(claude_screen("? for shortcuts", model=None))
    assert (view.permission, view.model, view.model_label) == ("manual", None, None)
    assert agent_mode.claude_view(claude_screen("⏵⏵ accept edits on (shift+tab to cycle)", model=None)).permission == "accept-edits"


def test_claude_model_families_and_unknown_model_label():
    assert agent_mode.claude_view(claude_screen(CLAUDE_FOOTERS["plan"], model="Fable 5.2 · 7d 56%")).model == "fable"
    view = agent_mode.claude_view(claude_screen(CLAUDE_FOOTERS["plan"], model="Mystery 1 · 7d 56%"))
    assert view.model is None and view.model_label == "Mystery 1"


def test_claude_running_footer():
    view = agent_mode.claude_view(claude_screen("⏵⏵ accept edits on (shift+tab to cycle) · esc to interrupt"))
    assert view.running and view.permission == "accept-edits"


def test_claude_draft_text_is_not_an_empty_prompt():
    assert agent_mode.claude_view(claude_screen(CLAUDE_FOOTERS["plan"], prompt="\x1b[39m❯ fix the build")).prompt_empty is False
    assert agent_mode.claude_view(claude_screen(CLAUDE_FOOTERS["plan"], prompt="❯ ")).prompt_empty is True
    # A draft that runs over several lines.
    screen = claude_screen(CLAUDE_FOOTERS["plan"]).replace(f"\n{RULE}\n  Opus", "\n  second line\n" + RULE + "\n  Opus")
    assert agent_mode.claude_view(screen).prompt_empty is False


@pytest.mark.parametrize("screen", [
    "",
    "Do you want to make this edit?\n❯ 1. Yes\n  2. Yes, allow all edits during this session (shift+tab)\n  3. No",
    "$ ls\nfile.txt\n$ ",
    f"{RULE}\n❯ hi\n{RULE}",
])
def test_claude_view_is_none_when_not_at_the_prompt(screen):
    assert agent_mode.claude_view(screen) is None


CODEX_IDLE = """
  >_ OpenAI Codex (v0.173.0)
     ~/Repositories/_apps/gitkittie

• Permission selection requested: Read Only
› Ask Codex to do anything
  GPT-6.2-Sol medium · ~/Repositories/_apps/gitkittie
  ← for agents · ? for shortcuts                                                              ⚠ 1 warning · f2 to view
"""
CODEX_PERMISSIONS = """
  Update Model Permissions
  1. Ask for approval     Read and edit workspace files and run commands, with approval required for internet access or edits outside the
                          workspace
  2. Approve for me       Only ask for actions detected as potentially unsafe
  3. Full Access          Use with caution: Codex can edit files outside this workspace and access the internet without approval
› 4. Read Only (current)  Read workspace files, with approval required for edits or internet access
  enter select · esc back
"""


def test_codex_footer_model_and_idle():
    view = agent_mode.codex_view(CODEX_IDLE)
    assert (view.model, view.model_label, view.effort, view.idle) == ("gpt-6.2-sol", "GPT-6.2-Sol", "medium", True)
    assert agent_mode.codex_view(CODEX_IDLE.replace("Ask Codex to do anything", "refactor this")).idle is False
    working = CODEX_IDLE + "\n• Working (12s • esc to interrupt)\n"
    assert agent_mode.codex_view(working).idle is False
    customised = CODEX_IDLE.replace("GPT-6.2-Sol medium · ~/Repositories/_apps/gitkittie", "~/somewhere")
    assert agent_mode.codex_view(customised).model is None


def test_codex_permission_popup():
    popup = agent_mode.codex_popup(CODEX_PERMISSIONS)
    assert [(number, agent_mode.codex_permission(label), current) for number, label, current in popup.rows] == [
        (1, "ask", False), (2, "auto", False), (3, "bypass", False), (4, "read-only", True)]
    assert agent_mode.codex_popup(CODEX_IDLE) is None


def test_mode_fields_only_for_known_agents_and_screens():
    assert agent_mode.agent_mode_fields("claude", claude_screen(CLAUDE_FOOTERS["plan"])) == {
        "agent_permission": "plan", "agent_permission_source": "screen", "agent_model": "opus", "agent_model_label": "Opus 5.5"}
    assert agent_mode.agent_mode_fields("codex", CODEX_IDLE) == {"agent_model": "gpt-6.2-sol", "agent_model_label": "GPT-6.2-Sol"}
    assert agent_mode.agent_mode_fields("gemini", CODEX_IDLE) == {}
    assert agent_mode.agent_mode_fields("claude", "$ ") == {}


def test_hook_permission_modes():
    assert [agent_mode.hook_permission(value) for value in
            ("default", "acceptEdits", "plan", "auto", "bypassPermissions", "dontAsk", None)] == [
        "manual", "accept-edits", "plan", "auto", "bypass", None, None]


class FakeClaude:
    """A Claude Code pane: Shift+Tab cycles the modes it offers, and `/model` needs an idle, empty prompt."""

    def __init__(self, mode="manual", *, bypass=False, model="Haiku 5.5", reacts=True, running=False, draft="", dialog=False):
        self.cycle = ["manual", "accept-edits", "plan", "auto"] + (["bypass"] if bypass else [])
        self.mode, self.model, self.reacts, self.running, self.draft, self.dialog = mode, model, reacts, running, draft, False
        self.dialog = dialog
        self.presses = 0
        self.typed = []

    async def screen(self):
        if self.dialog:
            return "Do you want to proceed?\n❯ 1. Yes\n  2. Yes, allow all edits (shift+tab)\n  3. No"
        footer = CLAUDE_FOOTERS[self.mode] + (" · esc to interrupt" if self.running else "")
        prompt = f"❯ {self.draft}" if self.draft else PLACEHOLDER
        return claude_screen(footer, model=f"{self.model} · 7d 71%", prompt=prompt)

    async def keys(self, *names):
        for name in names:
            if name == "BTab":
                self.presses += 1
                if self.reacts:
                    self.mode = self.cycle[(self.cycle.index(self.mode) + 1) % len(self.cycle)]
            elif name == "Enter" and self.draft.startswith("/model "):
                wanted = self.draft.removeprefix("/model ")
                self.model, self.draft = {"opus": "Opus 5.5", "sonnet": "Sonnet 5.5", "haiku": "Haiku 5.5",
                                          "fable": "Fable 5.2"}.get(wanted, self.model), ""
            self.typed.append(name)

    async def text(self, value):
        self.draft += value
        self.typed.append(value)


def run(coroutine):
    return asyncio.run(coroutine)


@pytest.mark.parametrize("start", ["manual", "accept-edits", "plan", "auto"])
@pytest.mark.parametrize("wanted", ["manual", "accept-edits", "plan", "auto"])
def test_claude_cycles_to_every_mode(start, wanted):
    pane = FakeClaude(start)
    assert run(agent_mode.change_claude_permission(pane, wanted, FAST)) == wanted
    assert pane.mode == wanted
    assert pane.presses == (pane.cycle.index(wanted) - pane.cycle.index(start)) % 4


def test_claude_reaches_bypass_only_when_the_cycle_offers_it():
    pane = FakeClaude("auto", bypass=True)
    assert run(agent_mode.change_claude_permission(pane, "bypass", FAST)) == "bypass"
    pane = FakeClaude("manual")
    with pytest.raises(ModeError, match="not part of this session's Shift\\+Tab cycle"):
        run(agent_mode.change_claude_permission(pane, "bypass", FAST))
    # It gave up after one full cycle and ended where it began.
    assert pane.mode == "manual" and pane.presses == 4


def test_claude_gives_up_when_the_agent_does_not_react():
    pane = FakeClaude("manual", reacts=False)
    with pytest.raises(ModeError, match="did not react"):
        run(agent_mode.change_claude_permission(pane, "plan", FAST))
    assert pane.presses == 1


def test_claude_refuses_a_menu_or_question():
    pane = FakeClaude(dialog=True)
    with pytest.raises(ModeError, match="not at its prompt"):
        run(agent_mode.change_claude_permission(pane, "plan", FAST))
    assert pane.presses == 0 and pane.typed == []


def test_claude_stops_when_input_control_is_lost():
    pane = FakeClaude("manual")
    with pytest.raises(ModeError, match="Input control changed"):
        run(agent_mode.change_claude_permission(pane, "auto", FAST, still_allowed=lambda: pane.presses < 1))
    assert pane.presses == 1


def test_claude_model_switch_is_confirmed_by_the_footer():
    pane = FakeClaude("plan")
    assert run(agent_mode.change_claude_model(pane, "opus", FAST)) == "opus"
    assert pane.typed == ["/model opus", "Enter"]


def test_claude_model_switch_refuses_a_working_agent_and_a_draft():
    busy = FakeClaude(running=True)
    with pytest.raises(ModeError, match="is working"):
        run(agent_mode.change_claude_model(busy, "opus", FAST))
    drafting = FakeClaude(draft="fix the build")
    with pytest.raises(ModeError, match="text in it"):
        run(agent_mode.change_claude_model(drafting, "opus", FAST))
    assert busy.typed == [] and drafting.typed == [] and drafting.draft == "fix the build"


def test_claude_model_switch_fails_loudly_when_unconfirmed():
    pane = FakeClaude()
    with pytest.raises(ModeError, match="did not confirm"):
        run(agent_mode.change_claude_model(pane, "sonnet-unknown", FAST))


class FakeCodex:
    """A Codex pane with the /permissions and /model popups of 0.173."""

    ROWS = [("Ask for approval", "ask"), ("Approve for me", "auto"), ("Full Access", "bypass"), ("Read Only", "read-only")]

    def __init__(self, permission="ask", model="GPT-6.2-Sol", *, working=False, draft=False, broken_popup=False):
        self.permission, self.model, self.working, self.draft_text, self.broken_popup = permission, model, working, draft, broken_popup
        self.view, self.draft, self.log = "idle", "", []

    async def screen(self):
        if self.view == "permissions":
            rows = [f"{'›' if self.permission == key else ' '} {index}. {label}{' (current)' if self.permission == key else ''}  Some description"
                    for index, (label, key) in enumerate(self.ROWS, 1)]
            return "\n".join(["  Update Model Permissions", *rows, "  enter select · esc back"])
        if self.view == "confirm":
            return "\n".join(["  Enable full access?", "› 1. Yes, continue anyway  Apply full access for this session",
                              "  2. Cancel                Go back without enabling full access", "  enter select · esc back"])
        prompt = "› refactor this" if self.draft_text else f"› {self.draft}" if self.draft else "› Ask Codex to do anything"
        body = ["  >_ OpenAI Codex (v0.173.0)", ""]
        if self.working:
            body.append("• Working (3s • esc to interrupt)")
        return "\n".join([*body, prompt, f"  {self.model} medium · ~/Repositories/_apps/gitkittie", "  ← for agents · ? for shortcuts"])

    async def text(self, value):
        self.draft += value
        self.log.append(value)

    async def keys(self, *names):
        for name in names:
            self.log.append(name)
            if name == "Enter" and self.draft == "/permissions":
                self.draft = ""
                self.view = "idle" if self.broken_popup else "permissions"
            elif name == "Enter" and self.draft.startswith("/model "):
                self.model = {"gpt-6.2-astra": "GPT-6.2-Astra"}.get(self.draft.removeprefix("/model "), self.model)
                self.draft = ""
            elif name in ("Escape",) and self.view in ("permissions", "confirm"):
                self.view = "idle"
            elif name == "C-u":
                self.draft = ""
            elif name.isdigit() and self.view == "permissions":
                key = self.ROWS[int(name) - 1][1]
                if key == "bypass":
                    self.view, self.pending = "confirm", key
                else:
                    self.permission, self.view = key, "idle"
            elif name.isdigit() and self.view == "confirm":
                if name == "1":
                    self.permission = self.pending
                self.view = "idle"


@pytest.mark.parametrize("wanted", ["read-only", "ask", "auto", "bypass"])
def test_codex_permission_switch_is_confirmed_by_reopening_the_popup(wanted):
    pane = FakeCodex("ask" if wanted != "ask" else "read-only")
    assert run(agent_mode.change_codex_permission(pane, wanted, FAST)) == wanted
    assert pane.permission == wanted and pane.view == "idle" and pane.draft == ""


def test_codex_permission_already_set_changes_nothing():
    pane = FakeCodex("read-only")
    assert run(agent_mode.change_codex_permission(pane, "read-only", FAST)) == "read-only"
    assert not any(item.isdigit() for item in pane.log)


def test_codex_cancelled_full_access_is_reported():
    pane = FakeCodex("ask")
    original = pane.keys

    async def decline(*names):
        await original(*(("2" if name == "1" and pane.view == "confirm" else name) for name in names))
    pane.keys = decline
    with pytest.raises(ModeError, match="did not confirm"):
        run(agent_mode.change_codex_permission(pane, "bypass", FAST))
    assert pane.permission == "ask"


def test_codex_refuses_when_busy_or_drafting_and_cleans_up_a_missing_popup():
    for pane in (FakeCodex(working=True), FakeCodex(draft=True)):
        with pytest.raises(ModeError, match="working or has text"):
            run(agent_mode.change_codex_permission(pane, "read-only", FAST))
        assert pane.log == []
    broken = FakeCodex(broken_popup=True)
    with pytest.raises(ModeError, match="did not open"):
        run(agent_mode.change_codex_permission(broken, "read-only", FAST))
    assert broken.draft == "" and broken.log[-2:] == ["Escape", "C-u"]


def test_codex_model_switch_is_confirmed_by_the_footer():
    pane = FakeCodex()
    assert run(agent_mode.change_codex_model(pane, "gpt-6.2-astra", FAST)) == "gpt-6.2-astra"
    with pytest.raises(ModeError, match="did not switch"):
        run(agent_mode.change_codex_model(pane, "no-such-model", FAST))


# A real tmux server on a private socket, running a script that draws Claude Code's footer and cycles on Shift+Tab.
FAKE_AGENT = textwrap.dedent('''
    import os, sys, termios, tty
    modes = [("manual", "⏸ manual mode on"), ("accept-edits", "⏵⏵ accept edits on (shift+tab to cycle)"),
             ("plan", "⏸ plan mode on (shift+tab to cycle)"), ("auto", "⏵⏵ auto mode on (shift+tab to cycle)")]
    index = 0
    rule = "─" * 80
    tty.setraw(0)
    def draw():
        sys.stdout.write("\\x1b[2J\\x1b[H\\r\\n" + "\\r\\n".join([rule, "❯ \\x1b[2mTry something\\x1b[0m", rule,
                         "  Opus 5.5 · 7d 71%", "  " + modes[index][1]]) )
        sys.stdout.flush()
    draw()
    while True:
        data = os.read(0, 16)
        if data == b"\\x1b[Z":
            index = (index + 1) % len(modes)
            draw()
''')


@pytest.mark.skipif(shutil.which("tmux") is None, reason="tmux is needed")
def test_switching_against_a_real_tmux_pane():
    from terminal_host import Tmux
    root = Path(tempfile.mkdtemp(prefix="gk-mode.", dir="/tmp"))
    socket = root / "t.sock"
    script = root / "agent.py"
    script.write_text(FAKE_AGENT)
    tmux = ["tmux", "-S", str(socket)]
    try:
        subprocess.run([*tmux, "new-session", "-d", "-s", "fake", "-x", "100", "-y", "20", sys.executable, str(script)],
                       check=True, env={"PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "LANG": "en_US.UTF-8"})
        pane = agent_mode.TmuxPane(Tmux("tmux", {"s": str(socket)}, share_seconds=0), "s", "fake")
        deadline = time.monotonic() + 5
        while agent_mode.claude_view(run(pane.screen())) is None and time.monotonic() < deadline:
            time.sleep(0.05)
        assert agent_mode.claude_view(run(pane.screen())).permission == "manual"
        assert run(agent_mode.change_claude_permission(pane, "auto", Timing(settle=0.05, redraw=2, poll=0.02))) == "auto"
        assert agent_mode.claude_view(run(pane.screen())).permission == "auto"
    finally:
        subprocess.run([*tmux, "kill-server"], capture_output=True)
        shutil.rmtree(root, ignore_errors=True)


def test_hook_reports_claude_permission_mode_into_the_roster():
    import json
    import time
    from report_codex_activity import update
    from terminal_host import agent_roster
    state = update(None, {"session_id": "abc", "hook_event_name": "UserPromptSubmit", "permission_mode": "acceptEdits",
                          "prompt": "hi"}, None, agent="claude")
    assert state["permission_mode"] == "acceptEdits"
    roster = agent_roster(json.dumps({**state, "timestamp": int(time.time())}), "claude")
    assert (roster["agent_permission"], roster["agent_permission_source"]) == ("accept-edits", "hook")
    # A value that is not a plain word is never stored.
    state = update(None, {"session_id": "abc", "hook_event_name": "Stop", "permission_mode": "../x"}, None, agent="claude")
    assert "permission_mode" not in state
    # Codex hooks carry no such field here.
    state = update(None, {"session_id": "abc", "hook_event_name": "Stop", "permission_mode": "plan"}, None, agent="codex")
    assert "permission_mode" not in state
