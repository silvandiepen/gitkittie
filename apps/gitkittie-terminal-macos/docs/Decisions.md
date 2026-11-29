# Design decisions and implementation gates

| Proposed decision | Reason | Validation |
| --- | --- | --- |
| Start with iTerm2 rendering and a session browser | Existing keyboard profiles, selection, scrollback and split behavior matter to daily use. | Prototype a Toolbelt web view. Verify placement, keyboard focus and attachment to an existing window. Exact placement underneath vertical tabs remains open. |
| Keep the GitKittie Tasks sidebar as the intended interaction | Device sections preserve context when identical projects run on several machines. | Compare a day of switching between the Air, Pro, and VPS with today's workflow. Check that the local list remains quick to scan. |
| Start new shared terminals inside tmux | The host can keep the shell and its children alive across client disconnects. | Attach from two clients, resize, detach and reconnect over both LAN and tailnet. |
| Treat ordinary iTerm2 tabs as a separate adapter | The native API exposes session content and restart. A remote terminal requires verified behavior for key events, formatting, scrollback and resize. | Test existing tabs with Codex and a full-screen editor. Publish capability labels by adapter. Verify a shell restart and an explicitly configured agent restart independently. |
| Use the same job lifecycle for humans and agents | A VPS job should remain inspectable and recoverable when the parent or originating UI disconnects. | Run a Mac build alongside a VPS website check, interrupt the connection, then recover the result and verify source identity. |

## Delivery order

1. Prove live inventory and interactive takeover between two Macs and a Linux host. Include pre-existing sessions from the first test.
2. Add restart, reconnect, accessible device sections, and host-specific action labels. Verify scrollback search, key mappings, paste, mouse input, resizing, split panes and full-screen CLIs against direct iTerm2 use. Record deviations. iTerm2 documents constraints for mixing tmux and native panes in a single tab.
3. Add delegated commands, then coding-agent jobs, with isolated worktrees and recoverable results. Exercise authorization denial, duplicate requests and failed launches before enabling agent access.

A standalone native window remains an option if Toolbelt placement or interaction falls short. Evaluate the terminal behaviors above before choosing a renderer or promising iTerm2 parity. The first decision point is whether selecting a live session from another machine feels as immediate and predictable as switching a local tab.

## Technical references

- [iTerm2 tmux integration](https://iterm2.com/documentation-tmux-integration.html)
- [iTerm2 Toolbelt extension API](https://iterm2.com/python-api/tool.html)
- [iTerm2 session API](https://iterm2.com/python-api/session.html)
- [tmux session and client model](https://github.com/tmux/tmux/wiki/Getting-Started)
