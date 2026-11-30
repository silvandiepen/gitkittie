# Design decisions and implementation gates

Mac release builds should keep the same bundle identifier and designated signing requirement across updates so macOS can continue granting access to saved pairing tokens. The Air verified reuse across relaunch and a version-only update with Developer ID signing. An isolated ad hoc build reported a Keychain error, so its cached sidebar check only demonstrates order persistence.

The host owner can grant **Can Close** or **Can Close and Restart** to a paired device with input access. Both privileges start off. The host checks current permissions on each request and updates restart availability on existing attachments. Configured devices with restart permission retain both actions. Closing a tmux session ends its windows. Closing a native iTerm2 pane targets that pane. Managed job cancellation stays with the job's controls. On Mac, opening an idle session requests input by default, with a per-device toggle in the Sessions menu.

The iPhone sidebar shows the reported agent and state directly under the session name. For an existing Codex tmux session without a lifecycle report, the host uses the agent’s explicit Working indicator or idle prompt from the visible pane. Other content stays on the host, and an unrecognized screen yields an unavailable state. For a foreground Codex process explicitly launched with a conversation ID, Terminal also checks the local lifecycle events for that exact conversation. A fresh root turn overrides an idle prompt while work continues in the background. Only activity status leaves the host.

The bundled Mac tmux configuration removes `NO_COLOR` inherited from the launcher. The migration applies to GitKittie's known default files. Existing programs keep the environment they started with, and users can still set `NO_COLOR` from their shell configuration.

For new sessions on the local Mac, the starting folder uses the native macOS open dialog. Sessions on another device use the host's folder browser because the paths belong to that device. The host validates the chosen folder against the selected project grant.

The macOS session browser uses the same native split view, sidebar list style, and shared colors as Tasks. The split view supplies the draggable divider and system sidebar toggle. The footer gives access to session creation and Server Mode.

| Proposed decision | Reason | Validation |
| --- | --- | --- |
| Start with iTerm2 rendering and a session browser | Existing keyboard profiles, selection, scrollback and split behavior matter to daily use. | The prototype rendered in the existing Toolbelt to the right of the terminal. Its button reached the native activation API, but keyboard input after selection did not reach the target in the probe. Keep the standalone client as the working session browser. |
| Keep the GitKittie Tasks sidebar as the intended interaction | Device sections preserve context when identical projects run on several machines. | Compare a day of switching between the Air, Pro, and VPS with today's workflow. Check that the local list remains quick to scan. |
| Start new shared terminals inside tmux | The host can keep the shell and its children alive across client disconnects. | Attach from two clients, resize, detach and reconnect over both LAN and tailnet. |
| Treat ordinary iTerm2 tabs as a separate adapter | The native API exposes session content and restart. A remote terminal requires verified behavior for key events, formatting, scrollback and resize. | Test existing tabs with Codex and a full-screen editor. Publish capability labels by adapter. Verify a shell restart and an explicitly configured agent restart independently. |
| Use the same job lifecycle for humans and agents | A VPS job should remain inspectable and recoverable when the parent or originating UI disconnects. | Run a Mac build alongside a VPS website check, interrupt the connection, then recover the result and verify source identity. |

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

On return from the browser, iOS checks the live attachment. A reconnect can request free input if that attachment previously had it. Releasing input or yielding it to another client clears that preference.

Amesh's node transport signs outbound requests with a device identity and reports inventory, vitals and ordered events to a control server. That is a reference for off-network presence and delegated pairing. Its command and event API does not carry Terminal's interactive PTY byte stream. The Claude adapter reports structured approvals. The Codex exec adapter currently declares approvals unsupported, so the app can show actions according to the adapter's advertised capabilities.

## Approval for nearby pairing

A requesting device generates its Terminal credential locally and sends its hash over the pinned LAN connection. The accepting Mac registers that hash only after an explicit decision through its authenticated loopback connection. The verification ID binds the request to the host certificate so the user can compare the same ID on both devices. A request expires after 90 seconds, and the client can cancel it. The status receipt cannot open sessions or accept a request. Keep invites for host configurations that lack native approval.

## Remote access

Use the same authenticated Terminal protocol on LAN TLS and private Tailnet HTTPS. The Tailnet route supports connections away from the local network when both devices are connected to that private network. Keep SSH for setup, administration and scoped acceptance probes. For a user who cannot enroll a phone or host on the Tailnet, a simpler app-managed route remains a separate feasibility question.

## Development icon

Terminal uses the GitKittie family’s white glyph and offset shadow on a deeper purple tile. The macOS and iOS Debug configurations use a DEV ribbon styled after Tasks. Both Release configurations use the plain icon.
