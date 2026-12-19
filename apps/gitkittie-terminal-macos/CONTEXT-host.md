# Area brief: Agents host API and agent sessions

A Python (aiohttp) host owns tmux sessions; the Mac/iOS clients talk to it over `/v1/*`. The
Mac app starts its own helper on `127.0.0.1:47842` ("This Mac"). Overview: `docs/Architecture.md`.

## Files (`host/`)

| File | Owns |
|---|---|
| `terminal_host.py` | Routes (`add_get/post` ~l.1841-2140), `authenticate`, session inventory, attach (WebSocket), `serve_local_and_network` (local port + network port with TLS + optional relay port) |
| `desktop_host.py` | `LOCAL_PORT = 47842`, the Mac helper entry |
| `agent_question.py` | Detects Codex's queued `request_user_input` questions on the screen and answers them (`/v1/session-questions`) |
| `agent_approval.py`, `agent_mode.py` | Approval prompts and permission mode (`/v1/session-approval`, `/v1/session-agent-mode`) |
| `limit_switch.py` | Pure parts: recognise a limit-reached message, validate fallback settings, pick the account, anti-flapping history |
| `limit_switch_host.py` | Host side: scan sessions, Ask vs Automatic, the switch itself (`/v1/session-limit-switch`) |
| `process_tree.py` | Shared process-table read (2 s), one `ps` per pane tree, per-pane answers kept 12 s (`TTLCache`); see Decisions, "Inventory cost and caching" |
| `focus.py` | What an agent works on (`working_on`): the `gitkittie-focus` command and its shim, the transcript plan/prompt reader, the resolution order. Tests: `test_focus` |
| `sidebar_layout.py`, `session_git.py`, `session_move*.py`, `new_sessions.py`, `project_jobs.py` | Layout store, git per session, moving sessions, new sessions, jobs |

## Invariants

- Authentication: Bearer token (configured credentials or a paired device); a request carrying an
  `Origin` header is refused so a web page cannot attach. Pairing admin and appearance edits are
  only for the local `This Mac` device over plain `127.0.0.1` (`authorize_pairing_admin`).
- Every control route checks the device's rights (`control`, `restart`, `close_sessions`,
  `manage_host`); read-only devices may look, not change.
- `agent_question`: the agent's screen is the truth. A panel counts only while on the captured
  screen; keys are sent only after the same panel id was read again right before them. Questions
  leave the module as id, text, options, takes-text; never raw screen text. Rollout transcripts
  only supply texts while the panel is closed.
- `limit_switch*`: the host decides, not the agent. A switch copies the conversation to the
  fallback account, closes the old tmux session only once the agent is idle at the message, and
  restores through the restore path (same folder, worktree, name, conversation id, model, mode).
  The last prompt is never re-sent (could repeat work). The "monthly spend limit" message is a
  cap, deliberately not matched. Phrases were read from installed programs: update them in
  `limit_switch.py` and its tests together.
- Sidebar layout writes are revisioned (see `CONTEXT-sidebar.md`).
- Host tests open a separate scratch tmux server; never point them at the real one.

## How to check

- `cd host && ../.venv/bin/python -m unittest -v` (setup in `README.md`); narrow:
  `python -m unittest test_agent_question test_limit_switch`.
- Local API by hand: token from the helper's credentials, `curl -H "Authorization: Bearer ..." http://127.0.0.1:47842/v1/sessions`.
- Ship: `~/Repositories/_apps/gitkittie/tools/dev-ship terminal`.

## Known gaps

- `terminal_host.py` (2,275 lines) mixes routing, auth and session logic.
- `agent_question` depends on Codex 0.173 screen text; a Codex UI change breaks detection.
