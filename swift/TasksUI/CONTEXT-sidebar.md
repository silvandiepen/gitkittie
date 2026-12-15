# Area brief: Mac sidebar and window chrome

The Mac Tasks window copies GitKittie Terminal's look: a floating sidebar of button rows with
their own hover/pressed/selected fills (not the system list selection), no toolbar band, and
the window's own surface behind it.

## Files

| File | Owns |
|---|---|
| `swift/TasksUI/SidebarRow.swift` | `SidebarRow` (one click anywhere acts), `SidebarRowStyle` (padding 8/5, radius 8), `SidebarRowFill`, pointing-hand cursor, `SidebarFloatingBar` (material, inset). macOS-only except the fill |
| `apps/gitkanban-macos/GitKanban/Board/RootView.swift` | `NavigationSplitView`: sidebar `List` (top rows, favourites, repos > boards > parts), floating footer bar, board-suggestion and update notices, detail + `SyncFailuresBanner` |
| `apps/gitkanban-macos/GitKanban/App/GitKanbanApp.swift` `TerminalWindowChrome` | `containerBackground(Theme.window, for: .window)` + hidden toolbar background (macOS 15+), `toolbarBackground` before |
| `apps/gitkittie-terminal-macos/Sources/TerminalSidebarRow.swift` (Terminal repo) | The original; `SidebarRow` is a candidate to move into `GitKittieUI` and be shared |

## Invariants

- The sidebar `List` keeps no selection of its own: rows are buttons that select themselves
  (`selectedKeys`). Never reintroduce `List(selection:)`; it brings back the grey highlight.
- Metrics follow Terminal (8/5 padding, radius 8, board indent 0, part indent 16). Change them in
  both apps or in a shared component, not in one.
- No `.fixedSize(horizontal: false, vertical: true)` on text of unbounded length in the sidebar
  or under the board: the window measures minimum size at zero width, the text wraps per
  character, claims thousands of points, and the sidebar vanishes (GITKITTIE-121,
  `SidebarLayoutTests`).
- Selected rows add `.isSelected`; `dimmed` marks a board whose own part is selected.
- Scrollbars: use `.thinScrollers()` (`swift/GitKittieUI/ThinScrollers.swift`), which is
  `.scrollIndicators(.never)` underneath. Do not restyle `NSScroller`/`NSScrollView` by hand: build
  50-51 did and SwiftUI put the legacy style back on every layout (bar flickered, content shifted).
  Apply it on the window root and on each sheet/popover (separate windows). `ThinScrollerStyle`
  (AppKit) remains only for the terminal emulator's own scroller in Terminal.
- The title row holds only the small `TasksMark`; the sidebar toggle sits in the detail title row.

## Accessibility identifiers (UI tests / snap)

`sidebarAllTasks`, `sidebarSmartList`, `sidebarUpdates`, `sidebarReviews`, `sidebarFavorites`,
`sidebarProduct-<id>`, `sidebarPart-<part>`, `sidebarNew`, `sidebarSettings`, `queuedForSync`,
`providerAPIWarning`, `syncFailuresBanner` (+ `syncRetry/Remove/Show/Discard`),
`updateAvailable(Update|Dismiss)`.

## How to check

- `cd apps/gitkanban-macos && xcodegen generate && xcodebuild test -project GitKanban.xcodeproj -scheme GitKanban -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO`
  (`SidebarLayoutTests` hosts the real `RootView` offscreen).
- Look at it: `~/Repositories/_apps/gitkittie/tools/snap` scenes (being built); ship: `tools/dev-ship tasks --mac`.

## Known gaps

- `SidebarRow` is duplicated from Terminal rather than shared.
- Pre-macOS-15 fallback of `TerminalWindowChrome` is untested.
