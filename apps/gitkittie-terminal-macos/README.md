# GitKittie Terminal development

## Server Mode on Mac

For a local shell, choose **Add → New Session → This Mac → Home Folder**. The Mac app starts its local host automatically when its bundled helper is present.

Turn on **Server Mode** in the sidebar to make the Mac visible on the network. On the other device, choose **Add Host**, select that Mac, and tap **Request Pairing**. Confirm the IDs match and click **Accept** on the host. The requesting device connects automatically. Pairing invites and QR codes remain available for hosts that use invites.

In **Server Mode → Paired Devices**, choose **Remove Access** next to a device to disconnect it and invalidate its pairing. The shell keeps running. Use the refresh button to see a device that paired while the panel was open.

Turning Server Mode off ends network access. The Mac keeps its local terminal service, and its managed shells keep running. The mode is restored when the Mac app reopens. The app manages sessions created under **This Mac** in its own persistent tmux socket.

Use **Sessions → Previous Session** or **Next Session** to move between available rows in the Mac sidebar. Their shortcuts are Command–Option–Up and Command–Option–Down.

If an open terminal loses its connection, the app waits until the host confirms that the same session is still running. It then tries to reattach. The Mac can regain input for its local session if input is free. A remote attachment reopens in viewing mode.

To build the Mac app with its host helper, install the host requirements, tmux and PyInstaller 6.22.3 in the build environment. Run `host/build_macos_helper.sh .venv/bin/python` before `xcodegen generate`. Xcode includes the generated helper and its runtime in the Mac bundle. The iOS target needs only the client.

## Run the host manually

The macOS and iOS apps connect to a service running under the same user as the tmux sessions. Install Python 3.11 or later and tmux. Development uses tmux 3.8 and the basic remote-shell workflow also passed on Ubuntu with tmux 3.4.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r host/requirements.txt
umask 077
.venv/bin/python - <<'PY'
import json
import secrets

with open("devices.json", "x") as config:
    json.dump({
        "Mac": {"token": secrets.token_urlsafe(32), "control": True, "shell": True},
        "iPhone": {"token": secrets.token_urlsafe(32), "control": True},
        "iPad": {"token": secrets.token_urlsafe(32), "control": True},
    }, config)
PY
.venv/bin/python host/terminal_host.py --credentials devices.json
```

Start a session with `tmux new-session -s example` if the host has none. Pass `--socket /absolute/path` once per additional tmux server. Set `control` to `false` for a device that should only view sessions. To revoke a token, remove its entry and restart the service.

Use `xcodegen generate` and open `GitKittieTerminal.xcodeproj`. The `TerminalMac` scheme runs on the Mac and `TerminalMobile` runs on iPhone and iPad. On the host Mac or its iOS simulator, use `http://127.0.0.1:47822` to pair. From other devices, use a private HTTPS endpoint that forwards to the loopback service and supports WebSockets, such as Tailscale Serve. Use each device's own token and the final HTTPS address of the service, including any path prefix. [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve)

On the first build, Xcode may ask you to enable `SwiftTermBuildInfoPlugin`. Open that build issue in Xcode and review the plug-in at the pinned SwiftTerm revision before enabling it. Xcode remembers the decision for that revision and can validate it on subsequent command-line builds.

For a device build, select an Apple development team with a local signing identity and a provisioning profile that covers your devices. Xcode automatic signing can reuse a cached, Xcode-managed profile. To build with that profile from the command line, use `xcodebuild -scheme TerminalMobile -destination 'generic/platform=iOS' CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=YOUR_TEAM_ID build`.

Use a locally signed Simulator build when testing pairing. An unsigned compile check with `CODE_SIGNING_ALLOWED=NO` can build the app, but the Simulator Keychain may reject adding host credentials.

When you create a shell in the app, it opens with input ready if the host grants you control and input is free. This works for local and remote hosts on Mac, iPhone and iPad. Opening an existing local Mac shell also requests free input. For an existing remote session, choose **Take Control** to type. **Release** returns to viewing. Directly attached tmux clients keep their existing input access. Choose **Session Actions → Detach** to return to the session list while the shell keeps running.

Tap a web link on iPhone or iPad, or hold Command and click it on Mac, to open it on your current device. Click or tap menu items in terminal programs that handle mouse clicks. The terminal sends those clicks only while you have input.

Choose **Session Actions → Add Image** to paste an image or choose an image file. iPhone and iPad also offer the photo library. Drag an image onto the terminal on Mac or iPad. While you have input, Terminal transfers the image to private temporary storage on the connected host and inserts a quoted path at the cursor. The remote CLI can use that path as a file reference. The host removes these images when its listener stops.

On iPhone and iPad, **Compose** opens a native editor for commands, prompts and sign-in replies. **Insert** puts the draft at the terminal cursor. **Send** also presses Return. Drafts stay in memory when you switch sessions or lose the connection. The keyboard button gives you live keystrokes and shortcuts for full-screen tools.

Choose **Add → Sign In to a Tool**, then select a host and an installed tool. Terminal starts a private session for Claude Code, Codex or GitHub CLI. Open the displayed sign-in page on your current device. Copy the terminal's device code for Codex or GitHub CLI, or paste the browser's response into the terminal for Claude Code. The CLI saves its own credentials on the host. Once sign-in finishes, press Return to close the sign-in session.

When a host has six or more sessions and at least one belongs to a project, the sidebar offers **Group by Project**. Select a project heading to collapse or expand its sessions. Sessions without a project remain directly under their host. Choose **Show Flat List** to turn grouping off.

The gauge next to a paired host opens **Device Stats**, including memory and free space on the volume that contains the host account’s home folder. Choose **Edit Appearance** there or from the host's sidebar menu to change the displayed name, color and icon on that client.

A standard remote pairing grants viewing and input. On the host Mac, open **Server Mode → Paired Devices** and choose **Can Close** or **Can Close and Restart** next to the device. To remove those privileges, choose **Standard**. On a headless host, use the pairing CLI’s `devices` command to find the device ID, then run `session-access DEVICE_ID close`, `session-access DEVICE_ID restart`, or `session-access DEVICE_ID input` against the same store. The permissions apply to existing pairings. For a device configured in the credentials file, `"restart": true` grants both actions. Choose **Session Actions → Restart a Pane** in a tmux session, then review the pane, host and launch directory before confirming. The host tries a graceful stop first. If the pane keeps running, force restart requires a second confirmation. Restart launches the configured login shell in that pane. The host stores outcomes in a private SQLite file alongside the device credentials.

## Pair a device without typing an address

**Add Host** lists nearby GitKittie Terminal servers. Select a nearby Mac and use **Request Pairing** to connect with its owner's approval. For a VPS outside the local network, choose **Add Host → Use a Pairing Invite**. Paste a one-time invite issued by the VPS administrator and choose **Pair**. The invite carries the private HTTPS address, uses the name advertised by the host, and expires after ten minutes. For a Tailscale HTTPS address, the client must be connected to the same Tailnet.

If one Mac shows different sessions on two clients, compare the paired host with the name shown in Server Mode. A Mac can run several independent Terminal listeners, each with its own address and port. In Add Host, choose the entry advertised by Server Mode. Compare the live sessions before removing an older pairing.

If a Mac reports that it cannot access a saved host token after an app update, choose **Allow Keychain Access** below that host and approve access in macOS. Terminal can then retry using the saved pairing.

The headless service can use an existing private HTTPS reverse proxy or serve TLS directly. For direct TLS, set `--bind-address` to the LAN interface address and provide `--tls-certificate` and `--tls-key`. When you create the invite, pass the same certificate to pin it on the client.

For remote Mac access, configure a private Tailscale Serve HTTPS endpoint to forward to `http://127.0.0.1:47845`. This listener runs while Server Mode is on. Open **Server Mode** to generate an invite for the configured endpoint. A device paired through that invite can reconnect while it is signed into the same Tailnet. Nearby discovery continues to use Bonjour.

```sh
umask 077
python3 host/terminal_pairing.py --store pairings.sqlite3 invite \
  --url https://terminal.example.test:47822 --device "My iPhone" \
  --certificate terminal-cert.pem
```

Start the service with the same `--pairing-store pairings.sqlite3`. To advertise the endpoint on your LAN, start it with `--advertise-name`, `--advertise-url`, and `--advertise-interface`. The advertised URL must match the invite. HTTPS endpoints with a system-trusted certificate can omit `--certificate`. To issue a view-only invite, pass `--view-only`.

A direct TLS listener can also advertise approval-based pairing when the URL points to its `--bind-address` and `--port` and a loopback `--local-port` is configured for approvals. An advertised proxy URL uses pairing invites.

Use `python host/terminal_pairing.py --store pairings.sqlite3 devices` to see paired devices and `revoke <id>` to disconnect one and invalidate its token.

On a Linux VPS, use a dedicated non-root account and bind the HTTPS listener to its private Tailnet address. The client can scan or paste an invite containing that address. When systemd manages the HTTP service, use a persistent tmux socket and configure the unit to stop only its main process so that restarting the listener leaves the shells running.

## Start a regular shell

Pair the client with a terminal host running on the Mac where you want your commands to execute. If there is already a tmux shell on that host, select it in the session list and choose **Take Control**. You can also create one on the host with `tmux new-session -d -s 'Local Shell' -c "$HOME"`. When using an explicit socket, pass the same `-S /path/to/socket` to `tmux` that the host uses.

To start a shell from the client, add `"shell": true` to a trusted device’s credential entry and restart the host. Choose **Add → New Session**, select the host and **Home Folder**, then choose **Start**. A blank session name becomes **Shell**. The host uses its default tmux socket or the first configured socket and starts the user's shell in their home directory. You can run ordinary commands there and close the app while the shell keeps running. Paired clients can reopen the same shell.

Under **Starting Folder**, type an absolute path or choose **Browse Folders**. The picker reads folders on the selected host. A project grant allows folders inside that project. A Home Folder grant allows the host account to choose any directory it can open. Recovery remembers the verified starting folder.

## Create a session in a project

Set up a local `projects.json` like the example below and start the host with `--projects projects.json`.

```json
{
  "website": {
    "name": "Website",
    "directory": "/absolute/path/to/website",
    "socket": "default"
  }
}
```

Add `"projects": ["website"]` to the corresponding device credential and restart the host. The **Add → New Session** menu offers only the destinations configured for that device. Pick a host and project, then start a persistent shell in the displayed directory. Use `socket-1` for the first explicit `--socket` on the host.

When a managed shell has ended, open the ellipsis next to its host name and choose it under **Closed Managed Sessions**. Check the host, project and directory, then choose **Start**. This starts a fresh login shell. The previous process and its in-memory state ended with the original session. The menu shows up to 20 recent closed sessions that the device is allowed to start.

## Ordinary iTerm2 panes

On a Mac running iTerm2, install the optional adapter with `.venv/bin/python -m pip install -r host/requirements-iterm2.txt`. Enable the iTerm2 Python API in its settings and start the host with `--iterm2`. Grant the script access if iTerm2 asks. The host must run under the same logged-in macOS user as iTerm2. Add `--no-default` for an iTerm2-only host.

Ordinary panes appear alongside tmux sessions. Paired devices with control permission can send keyboard input into the original pane while seeing its live screen. GitKittie leaves the native pane layout and local keyboard access in place. Use **Session Actions → Scrollback** to read, search or copy recent text from either adapter. tmux integration tabs and gateways are omitted from the iTerm2 list because the tmux adapter handles those sessions. Plain text pastes use the keyboard input channel. Pastes containing newlines or other control characters require confirmation, since they can act as keystrokes in the running program. While controlling a session, **Session Actions → Send Ctrl-C** sends an interrupt keystroke.

The native pane header shows **Keyboard only**. iTerm2's Session API can target keyboard input to a specific pane. The API offers no way to send pointer events to that pane, so click and drag interaction through GitKittie is available in tmux sessions with mouse reporting enabled. [iTerm2 Session API](https://iterm2.com/python-api/session.html)

For a device with restart permission, **Session Actions → Restart Pane** shows the current process and its iTerm2 profile. If the profile opened a login shell, the confirmation offers **Restart Shell**. A command you typed into the old shell must be started again. A profile with a configured command runs that command again. iTerm2 stops the current process immediately and GitKittie follows the replacement in the original tab. Use **Last Restart** in the sidebar toolbar to recover the recorded outcome.

## iPhone prompts and screenshots

In a live session, **Compose → Enhance Prompt** can clarify the draft or turn it into a plan with completion checks. Use your own OpenAI API key, which Terminal keeps in the device’s Keychain. **Generate with OpenAI** sends the draft text to OpenAI. **Use Draft** copies the suggestion into the editor for review. Sending it to the terminal is a separate action. Enhance Prompt is unavailable in tool sign-in sessions.

To share a screenshot, choose **Terminal** in the iOS share sheet while viewing an image and pick a session. Terminal queues the image on the phone, then uploads it and inserts its path at the cursor when you open that session and have input. It leaves Return to you.

Both the iOS app and the share extension need provisioning profiles with the `group.app.hakobs.gitkittie.terminal` App Group. The shared container holds the session picker’s metadata and queued images. Paired host credentials remain in Terminal’s Keychain.

## Sidebar order, shared names and text size

On Mac, drag a host’s name or a session row. A floating preview follows the pointer and a line marks the drop position. When you drop a host, its sessions move with it. Grouped sessions can move within their project. On iPhone or iPad, use **Reorder Sidebar** to show move handles for devices or sessions. Each client saves its own order and adds newly discovered items after the ones you’ve arranged.

Right-click a session on Mac, touch and hold it on iPhone or iPad, or open **…** in the active session. **Rename Session** saves the label on the host. Paired devices see the same session and label on their next inventory refresh. Renaming keeps the session reference, its process, and its input controller.

Use **… → Edit Host Appearance** next to a host name on its Mac to share its name, color and icon. A self-managed host can grant an administrator the `"manage_host": true` permission in its device credential. Paired clients display that host appearance and all sessions their credential can view. The edit action is available on hosts that support shared appearance and grant edit permission.

Use **Session Actions → Text Size** or pinch the live tmux terminal on iPhone or iPad. On Mac, press **⌘=**, **⌘−**, or **⌘0**. The text size is a preference on the device you’re using.

For a live Codex tmux pane with the optional activity hook, **Session Actions → Copy Codex Resume Command** copies a command after the host validates the active pane and its reported session ID. Run it in another terminal on that host with the same Codex profile.

## Show an agent’s reported state

An agent integration can report `running`, `waiting-for-input`, or `needs-attention` for its pane. GitKittie displays the report in the session list and terminal header. An idle shell has no agent status.

For tmux, set the pane option from the agent’s own pane. For example, when the agent asks for input:

```sh
tmux set-option -p -t "$TMUX_PANE" @gitkittie_agent_state "$(date +%s):waiting-for-input"
# Optional identity followed by active and finished subagent counts
tmux set-option -p -t "$TMUX_PANE" @gitkittie_agent_state "$(date +%s):running:claude:2:1"
```

Terminal identifies known agent executables in the active tmux pane. An empty status marker means Terminal recognized the agent and has no lifecycle report. A fresh report can also supply an identity, activity (including `done`), and subagent counts. For ordinary iTerm2 panes, use the iTerm2 Python API to set the session variable `user.gitKittieAgentState` to the same Unix timestamp and state string. Refresh the timestamp at least once a minute while the state is current. Reports expire after two minutes. On exit, unset the tmux option with `tmux set-option -pu -t "$TMUX_PANE" @gitkittie_agent_state` or set the iTerm2 variable to an empty string.

To show individual subagents, use a JSON report in the same option or variable. The report has a Unix `timestamp`, an `agent` identifier such as `codex`, a parent `state` and a `subagents` array. Each subagent has an `id`, `name` and `state`. Subagents can also report `queued`, `failed` or `cancelled`. Keep the report current and include display labels and states only. Open **Session Actions → Subagents** to inspect the roster.

For Codex CLI sessions in tmux, run `python3 host/report_codex_activity.py --print-hooks` to generate opt-in hook entries. Merge them into the existing Codex hooks configuration and review them in Codex. Pass `--tmux /absolute/path/to/tmux` if the host uses a bundled binary. The hook publishes names and states from lifecycle events for the calling pane. A report linked to the same live foreground Codex process stays visible beyond two minutes. Older or unbound reports and the resume command retain the two-minute freshness requirement. The hook publishes lifecycle metadata and leaves transcripts private. [Codex hooks](https://learn.chatgpt.com/docs/hooks#subagentstart)

For Codex running through its app-server daemon, launch it inside tmux with `python3 host/report_codex_activity.py --launch-codex`. Pass Codex arguments after `--launch-codex`, for example `--launch-codex resume CONVERSATION_ID`. The launcher passes the pane and process identity to the hooks. If the Mac app is installed in your Applications folder, you can use its bundled helper:

```sh
terminal_host="$HOME/Applications/GitKittie Terminal.app/Contents/Resources/HostRuntime/terminal-host"
"$terminal_host" agent-activity --print-hooks
"$terminal_host" agent-activity --launch-codex
```

For Claude Code in tmux, the **Agent Setup** sheet in the app can turn on the Claude activity hooks for each account. To merge them by hand instead, generate entries with `python3 host/report_codex_activity.py --agent claude --print-hooks` and merge them into Claude Code’s hook settings. The Claude set now also includes `PreToolUse` and `PostToolUse` hooks with the matcher `Agent`, which report the subagent task and model. Claude reports working, idle, done, needs attention, and subagent activity. The Working badge expires after two minutes without another event because an interruption can skip Claude’s Stop hook. [Claude Code hooks](https://code.claude.com/docs/en/hooks)

## Delegated command jobs

Configure an existing local Git checkout as a project. Set up a local `job-profiles.json` like the example below and start the host with `--job-profiles job-profiles.json` alongside `--projects`.

```json
{
  "website": {
    "check": {
      "command": ["/usr/bin/make", "test"],
      "trusted_revision": "<full approved commit ID>",
      "allow_snapshot": false
    }
  }
}
```

Add `"jobs": ["website/check"]` to the requesting device's credential entry. Add `"observe_jobs": ["website/check"]` to another device to let it see the terminal and result. Choose a trusted revision that is already available on the target. The CLI saves the job ID and its parent in a receipt when requested.

For privately signed HTTPS, pass `--ca-file /path/to/trusted-certificate.pem` before the CLI subcommand. Obtain that public certificate or its signing CA from the host administrator. The CLI still verifies the server name and certificate before sending a token.

On the parent terminal, use **Session Actions → Copy Session Reference** and pass the copied reference as `--parent`. In **Job Details**, select the parent to return to the same running terminal when its host is paired and that session is reachable. Older text references remain visible in the details.

```sh
python3 host/terminal_jobs.py --host "$TERMINAL_HOST" --token-file "$TERMINAL_TOKEN_FILE" \
  submit --request "$REQUEST_UUID" --project website --profile check \
  --revision "$COMMIT_ID" --parent "$PARENT_SESSION" --receipt job-receipt.json
```

Use the same request UUID to recover a submission if the connection drops. Retrying with the same receipt path preserves the original receipt. The CLI publishes the receipt only after writing it and rejects an existing path that belongs to another job. The CLI also supports `profiles`, `inspect JOB_ID`, `wait JOB_ID`, `cancel JOB_ID` and `artifact JOB_ID changes.patch`. A profile with `allow_snapshot` accepts an explicit staged binary Git patch based on the requested commit. Include selected untracked files by staging them when preparing the patch. Pass the reviewed patch with `--snapshot`.

The host runs the approved command in its own detached worktree. Results and worktrees remain under the private job directory next to the credentials file. Open **Job Details** in the Mac terminal header or under **Session Actions** on iPhone and iPad to see its status or cancel it. A worker uses a fresh home directory and a limited environment under the host service's OS user. Enable these profiles for trusted project code and snapshots.

Set `"isolation": "offline"` on a profile to run it in the OS sandbox. A profile with `"kind": "agent"` requires that setting. Offline jobs get a standalone detached checkout, private writable home and scratch directories, and read-only access to system tools. The sandbox blocks access to other jobs, service credentials and host networking. Offline agent commands need an executable that can operate locally.

An agent profile can expose individual runtime files with `"read_only_files": ["/absolute/runtime/model.gguf"]`. Include the runner, its libraries, and any launcher scripts the sandbox would otherwise be unable to read. Use absolute paths to regular files outside the project and host state. Choose filenames the runner actually opens. If a library loader expects a symlink name outside the system tool directories, make a regular copy under that name and list its path. A local model can run without a listener. For example, the macOS compatibility check used `llama-completion --device none -ngl 0` with approved GGUF weights.

Pass `--task-file instructions.txt` with `submit` for an agent that takes a task. The profile command reads the UTF-8 instructions from `$GITKITTIE_TASK_FILE`. The host allows up to 8 KiB and checks the instruction digest when the same request UUID is submitted again. The host keeps the original task in private job state. Job observers can see whatever the runner writes to its terminal and patch.

Linux requires `/usr/bin/bwrap` with user namespaces enabled. macOS uses the system Seatbelt runner `/usr/bin/sandbox-exec`, which Apple deprecates. The host fails the job if its required runner is unavailable. Keep the host's credentials and job state outside sandbox-readable tool directories.

Run the host integration tests with `cd host && ../.venv/bin/python -m unittest -v`. They open a separate scratch tmux server.

[Compatibility results](docs/Compatibility.md)
