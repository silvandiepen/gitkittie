---
id: TASKS-26
section: "§ 26"
title: "Sil's Tasks UI requests: reconcile merged work and keep board data stable"
date: 2026-11-28
status: accepted
---

# § 26. Sil's Tasks UI requests: reconcile merged work and keep board data stable

**Reconcile before implementing.** PRs #87, #95, #98, #103 and #104 already cover pieces of the
older requests. GITKITTIE-084's whole-review approve/reject and remove actions exist in both
platforms; Changes still requires a message because each affected file needs actionable feedback.
GITKITTIE-083's removable image controls and generation progress, and GITKITTIE-085's due date
picker, are already present. The screenshot requests still need the clearer OS-managed model state
and the remaining task-detail affordances below.

**Task summaries (GITKITTIE-080).** The home list's task/lane counts come from directory listings.
Persist those summaries and their refresh times in the app's existing defaults store. Show a
loading label when there is no cached summary, and return cached values immediately while a stale
summary refreshes in the background (five-minute freshness window). Keep the existing refresh
button as the explicit way to force an update.

**Task labels (GITKITTIE-122).** Tags are case-insensitive identities. On read and write, trim
whitespace, drop empty values, and retain only the first occurrence, preserving its spelling and
order. Centralize the write rule in `CardText.update` so UI and agent writes agree.

**Mac lane drop measurements (GITKITTIE-123).** Keep card frames in a non-observed reference box.
SwiftUI preference updates can refresh the measured values without invalidating the lane that
produced them; drop ordering continues to use the same frame midpoints.

**Compact navigation and task details (GITKITTIE-014, GITKITTIE-085).** On compact widths, the
review detail's custom back control uses only the chevron and keeps an explicit accessible label.
On regular widths it retains the “Reviews” text. The task's due date remains a date picker; the
assignee in the sticky task header is now a menu, matching the editable Details row below. Tint
the task action capsule with a translucent navy fill. In the task toolbar, make Edit a direct
button instead of an Edit item inside an ellipsis menu (GITKITTIE-029); Delete remains in the
lower task action menu.

**On-device model readiness (GITKITTIE-083).** Foundation Models reports `.modelNotReady` but
does not expose download progress or an ETA. Do not promise a retry in a few minutes. Explain that
iOS manages the download, point to Apple Intelligence settings, and name the configured AI-key
fallback. The screenshot's first attachment is unrelated; use the marked warning in the second.

**Limits.** The task-board service exposes attachment names but not image bytes to this session,
and the local `~/Repositories/tasks` checkout cannot write `.git/FETCH_HEAD`. The screenshot images
could not be inspected here; ambiguous requests remain open for visual confirmation rather than
being guessed from their filenames.
