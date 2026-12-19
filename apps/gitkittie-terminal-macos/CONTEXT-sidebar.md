# Area brief: Agents sidebar and session rows

The sidebar lists hosts (section headers), folders (groups) and agent sessions (button rows),
and is the reference look that Tasks copies (`swift/TasksUI/SidebarRow.swift` in the Tasks tree).

## Files

| File | Owns |
|---|---|
| `Sources/TerminalSidebarRow.swift` | Agent tint, `TerminalSidebarRowFill`, `TerminalSidebarMetrics` (base 8, step 14, icon 18, chevron 8, gap 6, row padding 8), row button style, host title, folder guide line |
| `Sources/TerminalSidebarFolders.swift` | `TerminalFolderRollup` (none / working / attention) and `TerminalFolderLabel` |
| `Sources/TerminalSidebarOrder.swift` | Local layout model: folders, membership, order, collapsed set; mutations (`addFolder`, `assign`, `place`, `setArrangement`) |
| `Sources/TerminalSidebarSync.swift` | `TerminalRemoteSidebar` (revisioned document), `saveSidebar`, `adopt`, legacy `merge` |
| `Sources/TerminalApp.swift` | Sidebar assembly: session rows (~l.2240-2330), folders (~l.1800), project groups, add/palette/stats controls |
| `host/sidebar_layout.py` | Host-side store behind `GET/PUT /v1/sidebar-layout` |

## Invariants

- One click anywhere on a row acts. Rows are buttons with their own fill, never the system list
  selection. A host-wide problem (`HostViewState.problem`) must not disable a row; only the
  session's own source error (`socketErrors`) blocks opening (docs/Decisions.md, "the sidebar
  never ignores a click").
- Every icon sits in the same 18 pt box; all positions come from `TerminalSidebarMetrics`, not
  literals. An agent sits one `step` in from its folder.
- The folder layout is shared per host: written whole with the revision it started from; a stale
  write returns the current layout (`.conflict`) and the client re-applies and retries. Collapsed
  state stays per device. Only a device with `may_edit` may write.
- A folder row shows the roll-up of its sessions (needs approval/input/attention beats working),
  so a collapsed folder still says when something needs you.
- Host limits: 200 folders, 5,000 members, 10,000 order entries, 80-char names; sessions unseen
  for 30 days are pruned, folders stay.
- Scrollbars via `.thinScrollers()` / `.scrollIndicators(.never)`, not AppKit restyling.

## Accessibility identifiers

`terminal-session-<name>` (value = spoken state, traits button + selected), `terminal-folder-<name>`,
`terminal-project-<name>`, `terminal-group-projects`, `terminal-add-menu`, `terminal-add-host`,
`terminal-sidebar-menu`, `terminal-palette-button`, `terminal-device-stats`, `terminal-server-mode`,
`terminal-retry-host`.

## How to check

- Host layout: `cd host && ../.venv/bin/python -m unittest test_sidebar_layout -v`.
- App: `xcodegen generate`, then build the TerminalMac scheme; look with
  `~/Repositories/_apps/gitkittie/tools/snap` (being built); ship with `tools/dev-ship terminal`.

## Known gaps

- `TerminalApp.swift` is ~5,000 lines; sidebar assembly is not separated from the rest.
- No Swift unit tests for `TerminalSidebarOrder` merge/adopt found in this tree.
