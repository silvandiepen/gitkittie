import asyncio
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

from report_codex_activity import LAUNCH_PID, LAUNCH_STARTED, OPTION, update
from terminal_host import Tmux, agent_roster


class CodexProcessTests(unittest.IsolatedAsyncioTestCase):
    def test_codex_stop_and_interrupt_report_different_states(self):
        event = {"session_id": "codex-thread"}
        current = update(None, {**event, "hook_event_name": "UserPromptSubmit"})
        self.assertEqual(current["state"], "running")
        current = update(current, {**event, "hook_event_name": "Stop"})
        self.assertEqual(current["state"], "done")
        current = update(current, {**event, "hook_event_name": "Interrupt"})
        self.assertEqual(current["state"], "idle")

    async def test_bound_activity_outlives_timeout_only_in_the_original_foreground_pane(self):
        await self.check_bound_activity("codex", "running", "UserPromptSubmit")

    async def test_claude_done_outlives_timeout_with_a_detached_hook(self):
        await self.check_bound_activity("claude", "done", "Stop")

    async def check_bound_activity(self, agent, state, event_name):
        compiler = shutil.which("cc")
        if not compiler:
            self.skipTest("A C compiler is needed for the foreground process fixture.")
        with tempfile.TemporaryDirectory(prefix="gkt-codex-") as scratch:
            root = Path(scratch)
            socket = str(root / "tmux")
            tmux = ["tmux", "-S", socket, "-f", "/dev/null"]
            command = root / agent
            source = root / "foreground.c"
            source.write_text(
                "#include <stdio.h>\n#include <stdlib.h>\n"
                "int main(int argc, char **argv) {\n"
                "  if (argc != 2 || system(argv[1]) != 0) return 1;\n"
                "  return getchar() == EOF;\n"
                "}\n")
            subprocess.run([compiler, str(source), "-o", str(command)], check=True)
            hook = Path(__file__).with_name("report_codex_activity.py")
            event = json.dumps({"session_id": "session", "hook_event_name": event_name})
            hook_command = [sys.executable, str(hook)]
            if agent == "claude":
                hook_command += ["--agent", agent]
                # Claude Code runs hooks in a separate OS session without a controlling tty.
                detached = f"import subprocess; subprocess.run({hook_command!r}, input={event!r}, text=True, check=True, start_new_session=True)"
                event_command = shlex.join([sys.executable, "-c", detached])
            else:
                event_command = f"printf '%s' {shlex.quote(event)} | {shlex.join(hook_command)}"

            def run(*args):
                return subprocess.check_output([*tmux, *args], text=True).strip()

            original = run("new-session", "-d", "-P", "-F", "#{pane_id}", "-s", "original", str(command), event_command)
            try:
                for _ in range(40):
                    stored = run("show-options", "-pqv", "-t", original, "@gitkittie_agent_state")
                    if stored:
                        break
                    await asyncio.sleep(.05)
                report = json.loads(stored)
                self.assertIn("process", report)
                self.assertEqual(report["agent"], agent)
                other = run("new-session", "-d", "-P", "-F", "#{pane_id}", "-s", "other")
                if agent == "codex":
                    self.check_detached_codex_report(run, hook_command, socket, original, other, report)
                report["timestamp"] = int(time.time()) - 180
                for pane in (original, other):
                    run("set-option", "-p", "-t", pane, "@gitkittie_agent_state", json.dumps(report))
                service = Tmux("tmux", {"test": socket}, share_seconds=0)

                async def activity():
                    return {item.name: item.agent_state for item in await service.sessions("test")}

                self.assertEqual(await activity(), {"original": state, "other": None})
                terminal = run("display-message", "-p", "-t", original, "#{pane_tty}")
                self.assertIsNone(agent_roster(json.dumps(report), agent, terminal))
                if agent == "claude":
                    run("set-option", "-p", "-t", original, "@gitkittie_agent_state",
                        json.dumps({**report, "state": "running"}))
                    self.assertIsNone((await activity())["original"])
                run("set-option", "-p", "-t", original, "@gitkittie_agent_state",
                    json.dumps({**report, "process": {**report["process"], "started": "old"}}))
                self.assertEqual((await activity())["original"], None)
                run("set-option", "-p", "-t", original, "@gitkittie_agent_state", json.dumps(report))
                run("send-keys", "-t", original, "Enter")
                for _ in range(40):
                    if "original" not in await activity():
                        break
                    await asyncio.sleep(.05)
                self.assertEqual(await activity(), {"other": None})
            finally:
                run("kill-server")

    def check_detached_codex_report(self, tmux, hook_command, socket, original, other, report):
        server_pid = tmux("display-message", "-p", "-t", original, "#{pid}")
        session = tmux("display-message", "-p", "-t", original, "#{session_id}").removeprefix("$")
        environment = {**os.environ, "TMUX": f"{socket},{server_pid},{session}",
                       LAUNCH_PID: str(report["process"]["pid"]), LAUNCH_STARTED: report["process"]["started"]}
        event = json.dumps({"session_id": report["session"], "hook_event_name": "SubagentStart",
                            "agent_id": "worker", "agent_type": "Reviewer"})

        def invoke(pane, **overrides):
            subprocess.run(hook_command, input=event, text=True, capture_output=True, check=True,
                           env={**environment, "TMUX_PANE": pane, **overrides}, start_new_session=True)

        invoke(other)
        self.assertEqual(tmux("show-options", "-pqv", "-t", other, OPTION), "")
        invoke(original, **{LAUNCH_STARTED: "reused-process"})
        self.assertEqual(json.loads(tmux("show-options", "-pqv", "-t", original, OPTION))["subagents"], [])
        invoke(original)
        bound = json.loads(tmux("show-options", "-pqv", "-t", original, OPTION))
        self.assertEqual(bound["process"], report["process"])
        self.assertEqual(bound["subagents"], [{"id": "worker", "name": "Reviewer", "state": "running"}])

    def test_claude_events_and_configuration_do_not_record_conversation_data(self):
        hook = Path(__file__).with_name("report_codex_activity.py")
        config = json.loads(subprocess.check_output([sys.executable, str(hook), "--agent", "claude", "--print-hooks"]))
        self.assertEqual(set(config["hooks"]), {
            "SessionStart", "UserPromptSubmit", "SubagentStart", "SubagentStop", "Stop", "StopFailure", "SessionEnd",
            "PreToolUse", "PostToolUse", "PermissionRequest"})
        for handlers in config["hooks"].values():
            self.assertEqual(shlex.split(handlers[0]["hooks"][0]["command"])[-2:], ["--agent", "claude"])

        event = {"session_id": "claude-thread", "prompt": "private prompt", "last_assistant_message": "private result"}
        current = None
        for event_name, expected in (("SessionStart", "idle"), ("UserPromptSubmit", "running"),
                                     ("SubagentStart", "running"), ("SubagentStop", "running"),
                                     ("Stop", "done"), ("StopFailure", "needs-attention")):
            current = update(current, {**event, "hook_event_name": event_name, "agent_id": "a123",
                                      "agent_type": "Explore"}, agent="claude")
            self.assertEqual(current["state"], expected)
            self.assertNotIn("private", json.dumps(current))
        self.assertEqual([{key: value for key, value in row.items() if key != "started"} for row in current["subagents"]],
                         [{"id": "a123", "name": "Explore", "state": "done"}])
        self.assertIsNone(update(current, {**event, "hook_event_name": "SessionEnd"}, agent="claude"))
