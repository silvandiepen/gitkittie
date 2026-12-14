# Area brief: review viewer and decisions

Reviewer-side screens for an agent's `review.md` request: the enlarged picture viewer (compare
and mark up), decisions, and answers that are chosen but not sent. Read this instead of the ten
files; the full app rules are in the app `AGENTS.md` files.

## Files (what each owns)

| File | Owns |
|---|---|
| `swift/TasksUI/ReviewImageComparison.swift` | Enlarged viewer: modes (Mark Up, Toggle, Side by Side, Overlay, Wipe), decision bar, `decide`/`askChanges`, `reviewImagePair` (own window on Mac, full-screen cover on iOS) |
| `ReviewImageFeedback.swift` | Mark-up editor on a picture; builds the drawing + note and sends a changes reply (`send()`) |
| `ReviewMarkupCanvas.swift` | Tools, zoom, canvas drawing (`reviewMarkupCanvas`, `reviewComparisonImage`) |
| `ReviewVideoAnnotator.swift` | Video annotations: pause, draw on the frame (embedded `ReviewImageFeedback` in frame mode), note, play on; marks shown around their time; list; Ask Changes sends `ReviewVideoAnnotationAttachment`s. Mac: in `ReviewVideoWindow`; iOS: full-screen cover from `VideoAssetView`'s Annotate |
| `ReviewMarkupInput.swift`, `ReviewTouchTap.swift` | Pointer/touch input; iOS two-finger tap = undo, three-finger tap = redo (`ReviewTouchTapClassifier`, pure, tested in `ReviewTouchTapTests`) |
| `ReviewImageContext.swift` | Side panel: request title, question, item note, earlier comments, notes |
| `ReviewDraftNotes.swift` | `ReviewDraftNotes.shared`: comment typed in a file's field, not yet sent. Not observed |
| `ReviewHeldStyle.swift` | The one look of "Answered, not sent": purple, paper-plane, dashed, words (never colour only) |
| Mac `apps/gitkanban-macos/GitKanban/Review/ReviewsScreen.swift` | Mac review screen, `decideSelection`, per-file row `decide` |
| iOS `apps/gitkanban-ios/GitKanban/Review/ReviewViews.swift`, `ReviewFullScreen.swift` | iOS list, full-screen pager, its `decide` |
| Model side (`swift/GitKanbanKit/.../ReviewHeldAnswers.swift`, `ReviewDecisions.swift`) | `submitDecision`, `decide(itemIDs:)`, held answers (`HeldDecision`) |

## Invariants

- A typed comment rides along with every decision: all deciders merge it via
  `ReviewDraftNotes.combine(typed, ReviewDraftNotes.shared.text(...))`, and after a successful
  write call `ReviewDraftNotes.shared.clear` (or `forget`). A new decision path must do the same.
- Bulk decide (`decideSelection`) sends a draft only when exactly one file has one
  (`ReviewDraftNotes.single`); never guess whose comment it is with several.
- One click per decision. Exception by design: a request with more than one thing to answer
  holds answers until one Send Answer (`model.heldCount`, `isHeld`); a single-thing request
  answers at once. Do not add confirm steps to either path.
- The viewer's comment field (`typedNote`, ids `changeComment`, `changeCommentField`) is always shown while the item
  is decidable, in every mode: Mac panel open = in the panel above the decisions, panel closed and iPhone = one row above
  the decision buttons. One state across modes; embedded `ReviewImageFeedback` hides its own field there. Cleared after a
  successful decision, kept after a failed one.
- Changes needs content: a picture sends drawing or typed/draft note; else the comment sheet.
  From a comparison mode, a typed/draft note sends in one click; with nothing to send, Changes opens the canvas.
- `deciding` guards double-submit in the viewer; the viewer closes only if the write succeeded.
- Held answers never rely on colour alone (icon + words + dashed outline); reuse `ReviewHeldStyle`.
- Mac and iOS share `swift/TasksUI`; platform splits use `#if os(macOS)` (window vs cover).

- iOS canvas: a short two-finger tap undoes (light haptic), a three-finger tap redoes, in every tool, using the
  same stacks as the toolbar. A second finger landing cancels the stroke in progress (`cancelGesture` restores the
  marks from before it), so no stray dot. Fingers that have moved under 10 pt do not pan or zoom yet, so a tap never
  nudges the picture. A pencil in use switches tap counting off (resting palm). Mac unchanged.
- Video annotations: time in seconds, marks normalized to the video frame (`ReviewVideoFrame.fittedRect` is where the
  picture sits in the player; the player layer is aspect-fit). Unsent ones live in `model.videoAnnotationDrafts`
  (closing the player keeps them); the model forgets them once written (`decide`, `sendHeldAnswers`). Each is sent as
  its own comment (`ReviewVideoAnnotation.commentText`) with the frame PNG as the comment's image; agents get it
  parsed as `video_annotation` (`AgentBoard.comments`).
- Narrow screens: the viewer's status (`statusLine`) is one line under the bar on a phone, and the decision
  buttons fall back to short words ("Changes") before they could truncate. Do not put a verdict chip over a picture.

## Accessibility identifiers (UI tests depend on them)

Viewer: `reviewComparisonMode`, `reviewComparisonCurrent`, `reviewComparisonToggle`,
`reviewComparisonImage`, `reviewMarkupCanvas`, video: `reviewVideoPlayer`, `reviewVideoPlayPause`, `reviewVideoAnnotate`,
`reviewVideoScrubber`, `reviewVideoAnnotation-<m:ss.s>`, `reviewVideoAnnotationSave`, `reviewVideoSend`, `openReviewVideoAnnotator`, `reviewZoomIn/Out/Fit`, `reviewContext`,
`reviewContextTitle`, `reviewContextToggle`, `reviewEnlargedStatus/Error/AcceptHint`,
`openSavedReviewMarkup`, `reviewHoldCompareLabel`. Comment: `changeCommentField/Send/Cancel`,
`reviewCommentSuggestions`. Send bar: `reviewSendAnswers`, `reviewHeldCount`, `reviewClearHeld`,
`reviewSendError`. Questions: `reviewQuestion-<id>`, `reviewAnswerButton-<id>`,
`reviewChangeAnswer-<id>`, `reviewClearAnswer-<id>`, `reviewOtherField-<id>`,
`reviewQuestionComment-<id>`, `reviewAnswered-<id>`. Screen: `reviewActionBanner/Undo/MoveAnyway`,
`reviewActionsSection`, `reviewDue`, `reviewRoundTag`, `reviewIdentityPrompt`, `allReviewsDone`.
iOS full screen: `fullScreenStatus-<Held|Waiting|title>`. Do not rename; add new ones.

## How to check

- Model: `cd swift/GitKanbanKit && swift test --filter 'ReviewHeldAnswers|ReviewDecision|ReviewSelection|ReviewMarkup|ReviewVideoAnnotation'`.
- Mac render: `xcodebuild test` for `ReviewScreensRenderTests` (command in the Mac `AGENTS.md`).
- iOS: `apps/gitkanban-ios/UITests/Review*UITests`; several need `scripts/seed-*-fixture.sh <udid>` first.
- Look at it: `~/Repositories/_apps/gitkittie/tools/snap` scenes (being built). Ship to devices: `tools/dev-ship tasks`.

## Known gaps

- `ReviewsScreen.swift` (1420 lines) and `ReviewViews.swift` (1647) hold duplicated per-row decide logic.
- No UI test covers the Mac viewer; only offscreen render tests.
