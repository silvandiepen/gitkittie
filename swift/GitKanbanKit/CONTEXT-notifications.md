# Area brief: notifications and push

A review request that newly needs an answer is announced once: instantly by a push from the relay
(GitHub App / GitLab hook -> APNs), and by the app's own checks as the fallback. The long
version is `apps/gitkanban-relay/docs/Push.md`; do not copy it here.

## Files

| File | Owns |
|---|---|
| `swift/GitKanbanKit/Sources/GitKanbanKit/AppModel+Notifications.swift` | Settings keys (reviews, board changes, badge), `NotificationRouter` (UN delegate), `startNotifications`, `post`, `reviewInboxDidLoad` (what is new vs `knownReviews`), `toAnnounce`, `boardSummariesDidRefresh`, `checkForNews` |
| `AppModel+Push.swift` | Device token -> relay registration per repo (`registerForReviewPushes`), `InstantNotificationState` per repo, `didReceiveRemoteNotification`, tap -> `openPushedReview` |
| `ReviewPush.swift` | Relay calls, `PushedReview`, `reviewNotificationID` (shared collapse id) |
| Mac `apps/gitkanban-macos/GitKanban/App/AppDelegate.swift` | Remote-notification hooks; 240 s `checkForNews` loop under `beginActivity` (App Nap off) |
| iOS `apps/gitkanban-ios/GitKanban/App/GitKanbanApp.swift` | Same hooks; `checkForNews` when the scene is active |
| `apps/gitkanban-relay/` (Cloudflare Worker) | `src/review-push.ts` (what newly waits), `apns.ts` (`collapseID`, levels), `devices.ts` (login-key audience), `github.ts`, `signature.ts` |

## Invariants

- Both `NotificationRouter` delegate methods (`willPresent`, `didReceive`) are `@MainActor`:
  UIKit aborts (state-restoration snapshot assertion) when a tapped notification's handler runs
  off the main thread. Keep the attribute on any new delegate method.
- Announce each thing once: a push's `apns-collapse-id` = `review-` + 32 hex of
  SHA-256(`<repo>|<request folder>`); the app posts under the same id (`reviewNotificationID` in
  Swift, `collapseID` in `src/apns.ts`; both tests share a vector, change both together). The
  app's check skips requests already pushed (`notePushAnnounced`) or still delivered.
- `notify:` levels: `urgent` time-sensitive alert, `normal` alert (default, also for unknown),
  `silent` background push, badge only. "Urgent only" still lets silent wake-ups through.
- First look never announces (`knownReviews` unset -> record only); board-change banners only
  when the count grows past what was announced (`announcedChanges`), off by default.
- Turning "Reviews to do" off removes the device from the relay (`unregisterFromReviewPushes`).
- A push triggers `checkForNews(force: true)`; budget rules apply (see `CONTEXT-github-budget.md`).
- Relay: live updates relay paths only; review pushes read one `review.md`, keep nothing, and
  never store or log the user's token. `CLIENT_FAMILY` (`src/signature.ts`) must equal
  `RelayClientProof.family` in `swift/GitKittieKit`; changing it locks out installed apps.
  Never deploy the relay from an agent session; secrets are Worker secrets, never printed.

## How to check

- `cd swift/GitKanbanKit && swift test --filter 'ReviewPush|ReviewPushOffer|Notif|Relay'`
  (`RELAY_URL=http://127.0.0.1:8787` also runs `RelayTests` against a local relay).
- Relay: `npm test -w @gitkittie/gitkanban-relay`, `npm run typecheck -w ...`, `npm run e2e -w ...`.
- On device: `tools/dev-ship tasks` (push needs a signed build; simulator gets no APNs token).

## Known gaps

- GitLab pushes are background-only: iOS may delay them or skip a force-quit app.
- No automated test for the `@MainActor` requirement; it only crashes on a device tap.
