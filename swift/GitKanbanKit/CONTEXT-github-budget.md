# Area brief: git-host calls and the call budget

Every read and write to a git host (GitHub, GitLab) goes through GitPont, is counted per
feature, answered from a validated local cache where possible, and held back when the account's
hourly budget runs low. The budget is one pool shared by all devices and tools on the account.

## Files

| File (`swift/GitKanbanKit/Sources/GitKanbanKit/`) | Owns |
|---|---|
| `ProviderHTTPClient.swift` | The only HTTP edge: `ProviderFeature` (appRefresh, agentAccess, outbox, reviewInbox, updates) set via `ProviderAccess` task-locals; in-memory + stored validators (`If-None-Match`), request coalescing, `ProviderBudget` read from `X-RateLimit-*` / `RateLimit-*`, per-account key (host + credential digest, no token stored), agent admission (`AgentProviderCall`) |
| `TaskStore.swift` | SQLite store (App Group, WAL): last copy of each file/folder, ETags, card index, history, budget. Rebuildable: losing it loses nothing git or the outbox lacks |
| `Outbox.swift` | Writes saved to disk first, sent in order in the background; reads overlaid with unsent writes; `ReadCache` fallback offline |
| `AppModel+LocalStore.swift` | `storedBoard` (no host call), `storageStatus`, `BackgroundCheckPolicy` |
| `AppModel+Notifications.swift` `checkForNews` | One round of background checks (see `CONTEXT-notifications.md`) |
| `AppModel+ReviewInbox.swift` | Review inbox load, tagged `.reviewInbox` |
| Mac `apps/gitkanban-macos/GitKanban/App/AppDelegate.swift` | 240 s loop calling `checkForNews` while `wantsBackgroundChecks`; iOS: `GitKanbanApp.swift` on active scene |
| `~/Repositories/_apps/gitkittie/apps/gitpont-gateway` | Optional VPS caching front door many devices share (`src/gateway.ts` policy) |
| git-pont `libs/swift/Sources/GitPontCore/GatewayHTTPClient.swift` | Client side: `GatewayConfiguration`, `GatewayPriority` (foreground / background) |

## Invariants

- No direct git-host calls outside GitPont: no provider URLs, REST/GraphQL, or "if GitHub"
  branches in products or `swift/*`. Missing feature: add it to GitPont (`~/Repositories/_libs/git-pont`).
  CI enforces it with `node scripts/check-host-calls.mjs` (one legacy exception: Bud's
  `GitHubPullRequestService.swift`, counted line by line).
- Background reads are conditional: stored validator -> 304 (GitHub does not charge it). Reads
  carry a `ProviderResource` (listing/tree/text/laneTexts); a listing validator can cover the
  bodies under it. Only responses with an ETag or listing version and <= 1 MB are persisted.
- Writes and write preparation always use `fresh = true` (outbox flush) and never a stale body.
- A person's action (opening a board, a change) is never held back by `BackgroundCheckPolicy`;
  only background rounds are. Exhausted budget skips even a forced (push) round until reset.
- Policy numbers: min spacing 60 s (a push `force` skips it), 15 min while budget is low or this
  device made >= 1,000 charged calls this hour (a fifth of 5,000 so five devices fit).
- Every new network path sets a `ProviderFeature` so the Storage line's counts stay honest.
- Gateway: never store a token (identity = SHA-256 of Authorization, memory only); foreground
  requests always reach GitHub when stale, only `X-GitPont-Priority: background` may be answered
  stale; change `X-GitPont-*` headers (Priority, Device-Key, Cache, Max-Age) only together with
  `GatewayHTTPClient`. Gateway binds 127.0.0.1/Tailscale; only `/webhook` (HMAC) may be exposed.
- Gateway tests run the real gateway against `tests/fakeGithub.ts`; do not mock its modules.

## How to check

- `cd swift/GitKanbanKit && swift test --filter 'BackgroundCheckPolicy|ProviderReadCache|ProviderBudget|TaskStore|Outbox'`
- `node scripts/check-host-calls.mjs` (repo root).
- Gateway: `cd ~/Repositories/_apps/gitkittie/apps/gitpont-gateway && npm test`; git-pont: `GatewayHTTPClientTests`.
- Release builds: `tools/dev-ship tasks`; the Storage line shows "Git host calls this hour".

## Known gaps

- Debug builds log per-feature counts (`ProviderCalls` logger); release builds do not.
- No test ties the AppDelegate 240 s loop to the policy; only `BackgroundCheckPolicyTests`.
