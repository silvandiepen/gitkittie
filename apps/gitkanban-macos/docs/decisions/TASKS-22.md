---
id: TASKS-22
section: "§ 22"
title: "Acknowledge in a review, favourite boards, swiping tasks between lanes (GITKITTIE-138, GITKITTIE-153, GITKITTIE-144)"
date: 2026-11-28
status: accepted
---

# § 22. Acknowledge in a review, favourite boards, swiping tasks between lanes (GITKITTIE-138, GITKITTIE-153, GITKITTIE-144)

**Acknowledge (GITKITTIE-138, duplicate GITKITTIE-139).** A review item can be marked
`status: acknowledged`: the reviewer has seen it and nothing needs doing, so no comment and no answer.

- It is a **decision, but a neutral one.** The item stops waiting (`waitingEntries`, the Waiting
  filter, Next waiting), counts in `awaiting_agent` until the agent handles it, and the summary
  has its own `acknowledged` count. It is not an accept, change or reject: `outcomeForStatus` is
  `null`, so no per-entry actions run, and `reviewOutcome` leaves acknowledged entries out. A
  request whose counted entries are all acknowledged has **no outcome** (`null`): no `on_accept`
  moves a card because someone only looked. Mixed with an approval, the approval decides.
- **TypeScript first**, then Swift, in lockstep (`review.ts`, `review-checks.ts`; `Review.swift`,
  `ReviewActions.swift`), with shared vectors `acknowledged.md` (all acknowledged → outcome `null`,
  nothing waiting) and `acknowledged-approved.md` (→ `accept`) and `acknowledged` in the summary
  of every vector. Checks parse the status too, but the apps offer Acknowledge on files only.
- **Agents see it as data:** `status: acknowledged` in `tasks reviews`, `to_handle` like any
  decision, handled with `tasks review handle <request> <item>` and nothing shipped. `AgentGuide.md`
  says so; the review workflow doc in `Agents/review-workflow.md` lists it with the other statuses.
- **Screens:** Acknowledge is a full-width row under Approve / Changes / Reject on iPhone (four
  buttons do not fit a phone), a fourth button on the Mac, in the file's context menu, in the
  bulk menus (All Waiting Files, the selection bar) and in the full-screen viewer. Teal, with the
  `eye` symbol, so it reads apart from the green of approved. Undo is the same as for any decision
  ("Back to waiting").

**Favourite boards (GITKITTIE-153).** `SelectedBoard.favorite` (stored only when set, so a saved
list reads back unchanged and keeps its pin when the board picker re-hands the list). Favourites
show in a Favorites group above the repositories, across every repo, ordered by name
(`FavoriteBoard.ordered`); a pinned board is not listed twice, so the Mac sidebar's selection tags
stay unique. Pin and unpin from the board's context menu on both apps, and from the iPhone board's
⋯ menu.

**Swiping a task between lanes (GITKITTIE-144).** In the iPhone lanes view a task swipes left to
the next lane and right to the previous one (`LaneSwipe.neighbour`, `AppModel.swipe`): the same
`moveCard` as dragging it or Move to. Only the ordered lanes count; the backlog is outside the
pipeline, so a backlog task swipes forward into the first lane and nothing swipes into a
backlog. The card follows the finger with the destination lane behind it and moves past 96 pt;
shorter, it springs back; a mostly vertical drag is a scroll and never a move. VoiceOver gets
"Move to <lane>" actions. A list row is not swiped: the list's swipe actions are for read marks.

**Status.** Accepted. Not done: Acknowledge on a browser check; Mac lanes view dates (GITKITTIE-145
is iPhone only).
