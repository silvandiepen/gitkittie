# Design decisions and implementation gates

Mac release builds should keep the same bundle identifier and designated signing requirement across updates so macOS can continue granting access to saved pairing tokens. The Air verified reuse across relaunch and a version-only update with Developer ID signing. An isolated ad hoc build reported a Keychain error, so its cached sidebar check only demonstrates order persistence.

The managed **This Mac** connection gets its credential from the local helper. Terminal retries when startup fails or a running helper exits unexpectedly. Automatic recovery is bounded when the helper keeps exiting shortly after startup. The sidebar offers a manual retry. Replacing the helper leaves existing tmux shells and saved pairings in place. After a Mac reboot the original processes are gone. Managed session records reopen fresh shells in their saved folders, and the empty sidebar offers older session records when their boot state is unavailable.

On Mac, the local host uses the credential issued by its bundled helper. A startup failure offers a local retry. If Server Mode cannot start, the app can launch the local-only service and keeps the user's Server Mode preference for the next launch.

The Mac host records the boot in which a managed shell was last seen alive. After reboot, authorized clients offer **Restore Previous Sessions** in the host section. The user chooses the sessions to reopen. Restoring uses the saved name and starting folder. For a managed Codex session with a verified conversation ID, the host launches `codex resume` using the saved Codex account folder. The host can learn the ID from the foreground Codex resume arguments or from a process-bound lifecycle report. Other sessions reopen as shells. Recovery menus show tmux’s last activity time when the host recorded it. Older records can lack that timestamp.

New Session offers up to five live tmux sessions whose active pane is in the chosen folder. The lookup requires permission to open a shell at that destination and returns the existing session's title and creation time. Starting a new shell stays the default.

On Mac, Open Terminal at Login uses the system login item. Reopen Terminal After a Crash watches for macOS crash signals and relaunches at most once in 90 seconds. Quitting normally or force-quitting leaves Terminal closed. Reopen Last Session remembers the last selected session and reconnects when Terminal launches. After a Mac reboot it can restore that Mac’s last open managed session, including its verified Codex conversation when available. Remote sessions reconnect by their existing identity. Other reboot candidates remain available under Restore Previous Sessions.

On iPhone and iPad, drag the terminal to read older output. The live renderer scrolls through its local buffer when available. At the top of that buffer, or when the live view only has the current screen, the same drag pulls in recent host output. Scrolling back to the bottom returns to live output and restores keyboard focus for the current controller. **Back to Live** also works as a direct action. The session menu keeps searchable scrollback. **Collapse Command Output** is on by default and shows muted one-line summaries for Codex `Ran` and `Explored` blocks in the live pane. Tapping a summary reveals its details. Folded output takes one display row, and earlier lines can fill the space it frees above the live prompt.

**Copy Link for Tasks** copies a Markdown link for a live session. It carries the host address and session generation. On the host Mac, the app uses the configured Tailnet address or the advertised LAN address for the link. Opening a link checks the current inventory with the receiving device's existing pairing before opening the session. A link can use the host Mac's loopback connection only when the link address matches that Mac's own advertised address.

Keep Mac Awake While Agents Work is off by default. When enabled, the Mac app checks live inventory from its local Terminal helper even when the last window is closed. A Working agent or active subagent holds a macOS idle-system-sleep assertion. The display follows the user's power settings. The assertion is released when local work ends, monitoring stops, or the app quits.

The host owner can grant **Can Close** or **Can Close and Restart** to a paired device with input access. Both privileges start off. The host checks current permissions on each request and updates restart availability on existing attachments. Configured devices with restart permission retain both actions. Closing a tmux session ends its windows. Closing a native iTerm2 pane targets that pane. Managed job cancellation stays with the job's controls. On Mac, opening an idle session requests input by default, with a per-device toggle in the Sessions menu.

The iPhone sidebar shows the reported agent and state directly under the session name. For an existing Codex tmux session without a lifecycle report, the host uses the agent’s explicit Working indicator or idle prompt from the visible pane. Other content stays on the host, and an unrecognized screen yields an unavailable state. For a foreground Codex process explicitly launched with a conversation ID, Terminal also checks the local lifecycle events for that exact conversation. A fresh root turn overrides an idle prompt while work continues in the background. For the sidebar, only activity status leaves the host.

The bundled Mac tmux configuration removes `NO_COLOR` inherited from the launcher. The migration applies to GitKittie's known default files. Existing programs keep the environment they started with, and users can still set `NO_COLOR` from their shell configuration.

Use distinct symbols and labels for Working, Idle, and Done. A session counts as Working while a reported subagent is active. Explicit Waiting for input and Needs attention take priority. Codex's completed root turns show Done, and aborted turns show Idle. A journal event replaces a hook state when the event is newer than the hook's recorded second.

Subagent reports list each subagent's type, a short task label, model, state, start time and parent. Subagent prompts and transcripts stay on the host and are never stored or sent. Parent-session conversation text reaches paired devices through the Chat view described below. A finished subagent stays visible until the next turn starts.

The Chat view reads the agent's own conversation file on the host (Claude Code or Codex) in pages from the end, normalised and size-limited. Conversation text, including prompts and replies, now reaches paired devices that may view the session. The file formats are private to the agents and may break on an agent update. Chat is for reading and copying; prompts, approvals and menus stay in the terminal. Subagent conversations are not shown yet. The Markdown renderer is native SwiftUI ported from Amesh and is meant to be replaced by a native Swift build of the Nizel core.

Agent Setup checks each account for the activity hooks and for the link to the global instructions. Fixes run only from an explicit user action through `POST /v1/agent-setup`. A fix merges into existing files: hooks go into `settings.json`, and the instructions link is an appended, marked block in the account's `CLAUDE.md`. A file that cannot be parsed, or that is a symlink, is refused rather than changed. Fixes need host administration rights. The instructions folder defaults to `~/Projects/Agents` until there is a setting for it, and the host option `--agent-instructions` overrides it. Codex hooks are reported as not checked.

On macOS, New Session defaults to the current Mac when available. Starting folders on that Mac use the native macOS open dialog. The dialog opens in the last selected folder, and New Session lists earlier selections. The list also includes successful launches recorded by the host for the same device and its current project grants. Sessions on another device use the host's folder browser because the paths belong to that device. The host validates the chosen folder against the selected project grant.

New Session can start Claude Code or Codex with a model, a permission level and an account. The host builds the command from a fixed vocabulary and a validated model name. A client never sends a command line. The agent runs inside the user's interactive login shell, so shell functions and aliases apply, and the shell stays when the agent exits. An account is a signed-in configuration folder in the host user's home. A chosen account is set for that process only and bypasses shell functions. "Automatic" leaves the shell's own rule in charge. Only an account's folder name and display name leave the host.

The macOS session browser uses the same native split view, sidebar list style, and shared colors as Tasks. The split view supplies the draggable divider and system sidebar toggle. The footer gives access to session creation and Server Mode.

| Proposed decision | Reason | Validation |
| --- | --- | --- |
| Start with iTerm2 rendering and a session browser | Existing keyboard profiles, selection, scrollback and split behavior matter to daily use. | The prototype rendered in the existing Toolbelt to the right of the terminal. Its button reached the native activation API, but keyboard input after selection did not reach the target in the probe. Keep the standalone client as the working session browser. |
| Keep the GitKittie Tasks sidebar as the intended interaction | Device sections preserve context when identical projects run on several machines. | Compare a day of switching between the Air, Pro, and VPS with today's workflow. Check that the local list remains quick to scan. |
| Start new shared terminals inside tmux | The host can keep the shell and its children alive across client disconnects. | Attach from two clients, resize, detach and reconnect over both LAN and tailnet. |
| Treat ordinary iTerm2 tabs as a separate adapter | The native API exposes session content and restart. A remote terminal requires verified behavior for key events, formatting, scrollback and resize. | Test existing tabs with Codex and a full-screen editor. Publish capability labels by adapter. Verify a shell restart and an explicitly configured agent restart independently. |
| Use the same job lifecycle for humans and agents | A VPS job should remain inspectable and recoverable when the parent or originating UI disconnects. | Run a Mac build alongside a VPS website check, interrupt the connection, then recover the result and verify source identity. |


In tmux, a Claude Code release may report its version as the foreground command. The host checks the process tree for a Claude process in the foreground on the same pane TTY. If there is no lifecycle state, the host uses the explicit working indicator or idle prompt footer and returns only the agent name and state.

New Session in a device’s menu opens the shared panel with that device selected. The host picker still offers the other eligible devices.

## Delivery order

1. Prove live inventory and interactive takeover from two Macs, an iPhone and an iPad, with sessions hosted on macOS and Linux. Include pre-existing sessions from the first test.
2. Add restart, reconnect, accessible device sections, and host-specific action labels. Verify scrollback search, key mappings, paste, mouse input, resizing, split panes and full-screen CLIs against direct iTerm2 use. Record deviations. iTerm2 documents constraints for mixing tmux and native panes in a single tab.
3. Add delegated commands, then coding-agent jobs, with isolated worktrees and recoverable results. Exercise authorization denial, duplicate requests and failed launches before enabling agent access.

The standalone native window is the current session browser. The public iTerm2 Toolbelt API exposes registration for an existing Toolbelt, with placement controlled by that container. Placement under vertical tabs would need a different integration. Evaluate the remaining terminal behaviors before promising iTerm2 parity. The first decision point is whether selecting a live session from another machine feels as immediate and predictable as switching a local tab.

## Initial implementation

The SwiftUI clients use SwiftTerm for live tmux attachments on macOS and iOS. A small Python host service owns the tmux client processes and separates view access from keyboard control. A private HTTPS reverse proxy lets both platforms use the same routes and avoids depending on a system SSH client on iOS. Releasing input or closing a view leaves the underlying tmux session running. Clients update inventory every eight seconds.

The input lease applies to GitKittie connections. Direct tmux clients and the local iTerm2 keyboard keep input access. For ordinary iTerm2 panes, the host uses iTerm2's screen capture API and targeted text input. This preserves the native renderer's appearance and supports continued typing with the original process. The app labels these rows as live previews. The session header labels which direct clients retain input. [Compatibility results](Compatibility.md) cover offline model-backed delegation on macOS and Linux and job recovery on the VPS. Native iTerm2 pointer interaction, physical iOS keyboard handoff, and the VPS's offline sandbox have separate verification results and limits.

The sidebar defaults to a flat list. Project grouping is an app preference and applies to hosts with at least six visible sessions and a project assignment. Project groups start expanded and group by project ID within their host. The client uses the configured project name when it has access to it, with the ID as a fallback. Untagged sessions stay at the host level.

The tmux attachment advertises OSC 8 hyperlinks. SwiftTerm resolves those links and plain web addresses, including soft wraps. The client opens HTTP and HTTPS locally on an explicit gesture. Clicks on terminal menus go through the same input lease as typing. Individual programs decide how to handle the pointer reports.

Sign-in uses the tools installed under the host account. The host maps each preset to a fixed local command and grants access to the initiating device. The session keeps one-time values in its visible terminal output. Terminal only copies a device code on request. The CLI handles account credentials and saves its own sign-in state. The board and the app inventory cache contain no sign-in links or codes.

## Pairing away from home

Previously paired hosts are reachable over the Tailnet when both devices are online. Hermes uses Tailscale Serve for trusted HTTPS. A paired client takes the display name from the authenticated host inventory. Nearby discovery uses Bonjour on the local network.

Both Macs use Tailscale Serve for private remote access, with a separate proxy listener active only in Server Mode. The Linux host is displayed as VPS. Its existing Tailnet DNS name remains the address used by paired devices.

The proposed headless pairing flow gives each approved Mac a revocable grant to review Hermes pairing requests. Either enrolled Mac can approve a request once. Hermes issues the new device credential and records the decision. A proposed Lobby-style alternative uses an outbound tunnel and forwards connection bytes to the host, where TLS terminates. This would allow remote access for users who choose a self-hosted relay.

## Technical references

- [iTerm2 tmux integration](https://iterm2.com/documentation-tmux-integration.html)
- [iTerm2 Toolbelt extension API](https://iterm2.com/python-api/tool.html)
- [iTerm2 session API](https://iterm2.com/python-api/session.html)
- [tmux session and client model](https://github.com/tmux/tmux/wiki/Getting-Started)

## Mobile input

Amesh keeps the editor separate from live output and renders permission controls from structured requests. Terminal uses the native editor pattern for raw tmux and iTerm2 sessions. Drafts stay in memory per session, and each explicit send uses the current attachment. The client does not replay raw input after a reconnect. Multiline drafts require bracketed paste. Agent approval buttons need an explicit provider response and permission model.

On iPhone and iPad, Compose uses a medium detent with a large detent for longer drafts. Insert, Send, and terminal keys stay in a bottom action bar. Tappable choices are available in the live terminal and Compose for recognized Codex numbered questions, model and reasoning pickers, supported Codex approvals, and Claude Code's workspace trust prompt. Codex numbered questions advance on the displayed number. The other screens use the agent's selection cursor and a separate **Confirm Selection** action after the updated cursor appears. Both actions recheck the viewport and use the current input lease. Keyboard mode handles notes and other terminal menus. [Codex question input handling](https://github.com/openai/codex/blob/rust-v0.172.0/codex-rs/tui/src/bottom_pane/request_user_input/mod.rs)

On return from the browser, iOS checks the live attachment. A reconnect can request free input if that attachment previously had it. Releasing input or yielding it to another client clears that preference.

Amesh's node transport signs outbound requests with a device identity and reports inventory, vitals and ordered events to a control server. That is a reference for off-network presence and delegated pairing. Its command and event API does not carry Terminal's interactive PTY byte stream. The Claude adapter reports structured approvals. The Codex exec adapter currently declares approvals unsupported, so the app can show actions according to the adapter's advertised capabilities.

## Approval for nearby pairing

A requesting device generates its Terminal credential locally and sends its hash over the pinned LAN connection. The accepting Mac registers that hash only after an explicit decision through its authenticated loopback connection. The verification ID binds the request to the host certificate so the user can compare the same ID on both devices. A request expires after 90 seconds, and the client can cancel it. The status receipt cannot open sessions or accept a request. Keep invites for host configurations that lack native approval.

## Remote access

Use the same authenticated Terminal protocol on LAN TLS and private Tailnet HTTPS. The Tailnet route supports connections away from the local network when both devices are connected to that private network. Keep SSH for setup, administration and scoped acceptance probes. For a user who cannot enroll a phone or host on the Tailnet, a simpler app-managed route remains a separate feasibility question.

## Mac notifications

While the Mac app is running with a window open, each inventory refresh of a paired host compares every session's agent state with the last successful refresh of that host. The Mac posts a system notification when a session's agent moves into waiting for input or needs attention, or goes from working to done. It stays quiet for a session seen for the first time, for a session without a reported agent state, for cached or offline data, when the state is unchanged, and when the app is frontmost with that session open. The title is the session name, the subtitle the host name, and the body names the agent ("is waiting for your answer", "needs attention" or "finished"). No conversation text is included. A newer notification replaces the older one for the same session, and it is removed when the session is opened or the agent starts working again. Two Settings toggles, both on by default, turn needs-you and finished notifications off. The system permission is requested when the first notification would be posted, and a refusal is final. Clicking a notification opens that session. With the last window closed only the local helper keeps being monitored (for Keep Mac Awake), so no notifications arrive until a window is open again. iPhone push needs a server and is a separate task.

## Development icon

Terminal uses the GitKittie family’s white glyph and offset shadow on a deeper purple tile. The macOS and iOS Debug configurations use a DEV ribbon styled after Tasks. Both Release configurations use the plain icon.

Terminal starts and resumes managed Codex sessions in inline mode so tmux can keep normal scrollback. Codex chat pages use a larger scan budget for tool-heavy journals. Opening a Codex conversation can load up to two earlier pages when the newest page contains little conversational text. The host signals when a forward scan stopped early so the client can continue across ranges with no displayable records.

## One AI key store for GitKittie

The Enhance Prompt OpenAI key lives in the GitKittie key store (`GitKittieNetworkKeys`), shared with Tasks and the other GitKittie apps through iCloud Keychain, not in an item private to Terminal. The key sheet says "Shared with all GitKittie apps on your devices (iCloud Keychain)" or "This device only". The old item is copied over on first read and removed once the copy is verified. Terminal iOS carries the shared keychain access group. Terminal Mac does not: a Developer ID build without a provisioning profile is killed at launch with that entitlement, so on the Mac keys stay on this device until a Developer ID profile for the app exists. The full record and the signing findings are in the Tasks decision TASKS-50.
