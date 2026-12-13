# GitKittie Terminal

**Product proposal · macOS, iPhone and iPad clients · macOS and Linux hosts**

Sit down at either Mac and pick up the terminal where a build or coding agent is already running. Your local tabs appear first. Below them, expand MacBook Pro or VPS and click a session to see its live output and continue typing. On iPhone and iPad, open the same host and session list, then take control to continue typing into the running terminal. The work stays on the device that owns its files, tools, and running processes.

## The session sidebar

Borrow the hierarchy and selection treatment from GitKittie Tasks. Give each device a collapsible section, use a tinted fill for selection, and keep the host and project visible over the terminal. Small lists stay flat. Optional project groups help when a host has many sessions. Support keyboard navigation, accessible state labels, and returning focus to the terminal after selection.

Pair each host on each device using its private HTTPS address and a device token. On connection, enumerate accessible sessions for the configured user, including sessions created before pairing and sessions opened outside GitKittie. Keep subscribed hosts current even while another device is selected. Reconcile on reconnect. An unreachable host shows its last-seen time and cached rows with actions disabled. A quiet terminal can still be running a build. Show agent states such as “Waiting for input” only when the agent reports them.

## What a session row can do

| Action | User-visible outcome |
| --- | --- |
| View | Watch the current terminal without sending input or interrupting its owner. |
| Rename | Change the session title shown on paired devices. |
| Take over | Continue the same process, working directory, and interactive program. Show who has control. Transfer input between participating clients and preserve the previous client's view where supported. Show shared-input behavior explicitly for independently attached clients. |
| Detach | Close this view. The host keeps the shell, build, or agent running. |
| Close session | Confirm before ending a tmux session or closing an iTerm2 pane. The host owner can grant this action to a paired device with input access. Configured devices with permission to restart panes can also close sessions. Delegated jobs have their own cancel action. |
| Restart | Show the device, project, running program, and launch information. Confirm before interrupting live work. Start a fresh process on the same host using a verified launch configuration. Show the new attempt and retain the previous outcome. The host owner can grant restart access to an existing pairing. |
| New session | Choose the host and project. Start a persistent terminal there and publish the row to connected clients. |

On Mac, **Sessions → Take Input When Opening Sessions** defaults to on. Terminal takes input if the session is free and the device can type. A current controller keeps input until they release it or another device explicitly takes over.

On Mac, use Command–Equals, Command–Minus, and Command–0 to change or reset terminal text size. On iPhone or iPad, use **Text Size** in the session menu or pinch on the terminal. The preference is saved on each device. Native iTerm2 captures use the font size configured in iTerm2.

On Mac, drag over text and choose **Copy** or press Command–C to copy it to the Mac you are using. Clicks still reach terminal programs with mouse support. Hold Option while dragging to send a drag to the program.

When the agent reports subagents, the sidebar and session show the count. Expand the sidebar row to see each reported subagent and its state, or open the list from the count in the session. Subagents run inside the parent agent and appear as separate terminal tabs only if they have their own terminal sessions.

Sessions running Claude Code or Codex get a **Terminal / Chat** switch. Chat shows the conversation as scrollable messages, loads older messages on demand as you scroll up, and lets you select and copy text. The terminal stays connected underneath, so switching back to Terminal shows the live session, and prompts and menus stay there.

### Sessions already running at first connection

| What the host exposes | Expected experience |
| --- | --- |
| Existing tmux session on a Mac or Linux VPS | Discover and attach to the live session, including an already attached one. Track individual windows and panes so restarting one job leaves its siblings running. For an externally created pane with unknown launch settings, offer a new shell in the known directory or ask the user to choose a launch configuration. |
| Existing ordinary iTerm2 tab on a Mac | A user-enabled local iTerm2 integration inventories the tab and its panes. Show the actual capabilities of each pane. Prototype live viewing, input handoff and native session restart on an already-running tab. Label the action “Restart shell” when iTerm2 started a shell and the user later typed an agent command. |
| Other terminal or process without a supported session interface | Show an explicit unsupported state where it can be identified. Offer to start a separate managed session. The original process continues independently. |

Restarting an agent creates a new process. Offer “Resume conversation” separately when the agent supplies a verified conversation identifier and supports resumption. A host reboot ends live processes. Retain enough launch metadata to offer an explicit restart after the host returns.

## A Mac delegates website checks to the VPS

An Arvik agent runs an Xcode build on the Mac. It asks the VPS to build and test the website at the same source revision. The VPS session appears in the sidebar with a link back to the Arvik session. Either Mac can inspect it. The parent gets the exit status and a result reference even if the initiating UI disconnects. A deterministic build runs as a command. Diagnosing a failing test can be delegated to a coding agent with its own checkout and a returned patch for review.

## Acceptance walkthrough

1. Before pairing, open an ordinary iTerm2 tab and a tmux session on the Pro, and start a tmux job on the VPS. Connect from the Air. Check inventory, capability labels, and live updates while a local tab is selected.
2. Take over a managed interactive agent halfway through a prompt. Verify the same process and visible state, submit input once, open that session on an iPhone or iPad and submit input there, then switch back to the Pro and verify input ownership. Test both the software and hardware keyboards on iOS. Repeat with a separately attached tmux client and check that the shared-input label is accurate.
3. Discover a pre-existing ordinary iTerm2 tab. Exercise each advertised operation with a shell and a full-screen program. If faithful interactive control fails, show the supported actions and record the compatibility gap before release.
4. Cancel a restart and verify the process keeps running. Confirm a restart and verify exactly one replacement on the named host, sibling panes intact, and a visible error if relaunch fails.
5. Disconnect the Air during a delegated VPS job. Reconnect and recover the same job and result. Repeat with a dirty working tree, a duplicate submission, and an offline host.
