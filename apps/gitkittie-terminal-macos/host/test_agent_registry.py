"""The data-driven agent registry: definitions, launch commands, capability flags."""

import json
import shlex
from pathlib import Path
from unittest.mock import patch

import pytest
from aiohttp import web

import agent_launch
import agent_setup

CAPABILITIES = {"state", "approvals", "mode", "chat", "usage", "move", "instructions", "hooks"}


@pytest.fixture
def home(tmp_path):
    tools = tmp_path / "bin"
    tools.mkdir()
    for name in agent_launch.AGENTS:
        (tools / name).write_text("#!/bin/sh\n")
        (tools / name).chmod(0o755)
    with patch.object(agent_launch, "login_shell", return_value="/bin/zsh"):
        yield tmp_path


def command(home, **choice):
    return agent_launch.launch_command(choice, str(home / "bin"), home)[1][4]


def sign_in(home, folder, name="auth.json"):
    (home / folder).mkdir()
    (home / folder / name).write_text(json.dumps({"tokens": {}}))


def test_every_agent_declares_a_label_and_known_capabilities():
    assert set(agent_launch.AGENTS) == {"claude", "codex", "opencode", "gemini", "grok"}
    for tool, agent in agent_launch.AGENTS.items():
        assert agent.label
        assert set(agent_launch.asdict(agent.capabilities)) == CAPABILITIES, tool
        # An account needs both a variable to select it and a folder to find it.
        assert bool(agent.account_variable) == bool(agent.account_folder), tool


def test_claude_and_codex_keep_every_capability_they_had():
    for tool in ("claude", "codex"):
        flags = agent_launch.asdict(agent_launch.AGENTS[tool].capabilities)
        assert all(flags[name] for name in CAPABILITIES - {"hooks"}), tool
    assert agent_launch.AGENTS["claude"].capabilities.hooks
    assert not agent_launch.AGENTS["codex"].capabilities.hooks


def test_agents_without_an_implementation_claim_nothing():
    for tool in ("opencode", "gemini", "grok"):
        assert not any(agent_launch.asdict(agent_launch.AGENTS[tool].capabilities).values()), tool


def test_claude_launch_commands_are_unchanged(home):
    (home / ".claude-work").mkdir()
    (home / ".claude-work" / ".claude.json").write_text(json.dumps({"oauthAccount": {"organizationName": "Arritech"}}))
    (home / ".claude.json").write_text(json.dumps({"oauthAccount": {"organizationName": "Home"}}))
    (home / ".claude").mkdir()
    work = shlex.quote(f"CLAUDE_CONFIG_DIR={home / '.claude-work'}")
    assert command(home, tool="claude") == "claude; exec /bin/zsh -l"
    assert command(home, tool="claude", permissions="bypass") == "claude --dangerously-skip-permissions; exec /bin/zsh -l"
    assert command(home, tool="claude", model="opus[1m]", permissions="accept-edits", account=".claude-work") == \
        f"env {work} claude --model 'opus[1m]' --permission-mode acceptEdits; exec /bin/zsh -l"
    assert command(home, tool="claude", account=".claude") == "env -u CLAUDE_CONFIG_DIR claude; exec /bin/zsh -l"
    for permission, words in {"plan": "--permission-mode plan", "manual": "--permission-mode manual",
                              "auto": "--permission-mode auto"}.items():
        assert command(home, tool="claude", permissions=permission) == f"claude {words}; exec /bin/zsh -l"


def test_codex_launch_commands_are_unchanged(home):
    sign_in(home, ".codex")
    sign_in(home, ".codex-work")
    work = shlex.quote(f"CODEX_HOME={home / '.codex-work'}")
    assert command(home, tool="codex") == "codex --no-alt-screen; exec /bin/zsh -l"
    assert command(home, tool="codex", model="gpt-5", permissions="ask") == \
        "codex --no-alt-screen --model gpt-5 --sandbox workspace-write --ask-for-approval on-request; exec /bin/zsh -l"
    assert command(home, tool="codex", permissions="bypass", account=".codex-work") == \
        f"env {work} codex --no-alt-screen --dangerously-bypass-approvals-and-sandbox; exec /bin/zsh -l"
    assert command(home, tool="codex", account=".codex") == "env -u CODEX_HOME codex --no-alt-screen; exec /bin/zsh -l"
    assert command(home, tool="codex", permissions="read-only") == \
        "codex --no-alt-screen --sandbox read-only; exec /bin/zsh -l"


def test_opencode_launch(home):
    assert command(home, tool="opencode") == "opencode; exec /bin/zsh -l"
    assert command(home, tool="opencode", model="anthropic/claude-sonnet-4", permissions="plan") == \
        "opencode --model anthropic/claude-sonnet-4 --agent plan; exec /bin/zsh -l"
    assert command(home, tool="opencode", permissions="bypass") == "opencode --auto; exec /bin/zsh -l"


def test_gemini_launch(home):
    assert command(home, tool="gemini", model="flash", permissions="accept-edits") == \
        "gemini --model flash --approval-mode auto_edit; exec /bin/zsh -l"
    assert command(home, tool="gemini", permissions="bypass") == "gemini --approval-mode yolo; exec /bin/zsh -l"
    assert command(home, tool="gemini", permissions="manual") == "gemini --approval-mode default; exec /bin/zsh -l"


def test_grok_launch_with_accounts(home):
    sign_in(home, ".grok")
    sign_in(home, ".grok-work")
    (home / ".grok-signed-out").mkdir()
    assert agent_launch.accounts("grok", home) == [{"id": ".grok", "name": "Default"}, {"id": ".grok-work", "name": "Work"}]
    work = shlex.quote(f"GROK_HOME={home / '.grok-work'}")
    assert command(home, tool="grok", model="grok-build", permissions="bypass", account=".grok-work") == \
        f"env {work} grok --model grok-build --permission-mode bypassPermissions; exec /bin/zsh -l"
    assert command(home, tool="grok", account=".grok") == "env -u GROK_HOME grok; exec /bin/zsh -l"


@pytest.mark.parametrize("tool", ["opencode", "gemini"])
def test_agents_without_accounts_refuse_one(home, tool):
    (home / ".gemini").mkdir()
    assert agent_launch.accounts(tool, home) == []
    with pytest.raises(web.HTTPBadRequest):
        command(home, tool=tool, account=".gemini")


@pytest.mark.parametrize("tool,choice", [("gemini", {"permissions": "auto"}), ("opencode", {"permissions": "ask"}),
                                         ("grok", {"model": "x; rm -rf ~"}), ("gemini", {"model": "-x"})])
def test_choices_are_validated_per_agent(home, tool, choice):
    with pytest.raises(web.HTTPBadRequest):
        command(home, tool=tool, **choice)


def test_a_missing_binary_is_refused(tmp_path):
    with pytest.raises(web.HTTPConflict):
        agent_launch.launch_command({"tool": "gemini"}, str(tmp_path), tmp_path)


def test_only_installed_agents_are_offered_with_their_capabilities(tmp_path):
    tools = tmp_path / "bin"
    tools.mkdir()
    for name in ("claude", "opencode"):
        (tools / name).write_text("#!/bin/sh\n")
        (tools / name).chmod(0o755)
    assert [item["id"] for item in agent_launch.options(str(tools), tmp_path)] == ["claude", "opencode"]
    info = agent_launch.info(str(tools), tmp_path)
    assert set(info) == {"claude", "opencode"}
    assert info["opencode"] == {"label": "OpenCode", "capabilities": {name: False for name in CAPABILITIES}}
    assert info["claude"]["label"] == "Claude Code" and info["claude"]["capabilities"]["hooks"] is True


def test_setup_offers_instructions_only_where_implemented(home):
    sign_in(home, ".grok")
    sign_in(home, ".codex")
    instructions = home / "Agents"
    instructions.mkdir()
    (instructions / "AGENTS.md").write_text("# Agents\n")
    agents = agent_setup.annotate(agent_launch.options(str(home / "bin"), home), home, instructions)
    accounts = {agent["id"]: agent["accounts"] for agent in agents}
    assert accounts["grok"][0]["instructions"] is None
    assert accounts["codex"][0]["instructions"] is False
    with pytest.raises(web.HTTPBadRequest):
        agent_setup.AgentSetup().apply("grok", ".grok", "instructions", str(home / "bin"), home, "tmux")
