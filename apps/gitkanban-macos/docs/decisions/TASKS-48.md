---
id: TASKS-48
title: Attach freehand feedback to an image review decision
date: 2026-12-02
status: accepted
---

# TASKS-48. Attach freehand feedback to an image review decision

**Context.** A font review needs one independently decidable entry for each glyph. The reviewer may need to show a specific curve, terminal, or spacing problem on the image.

**Decision.** Mark Up and Changes open a drawing canvas on iPhone, iPad and Mac. Clicking the image on Mac also opens the canvas when the reviewer can decide the item. It accepts a drawing, a written note, or both. Save a flattened PNG alongside the review and link it in that item's comment with its Changes decision. Keep the original file and the existing per-file decisions. Text-only and bulk feedback continue to use their existing composer. Review question and option image previews also offer Mark Up. Their annotated PNG is saved as a comment on the question and leaves its answer as it was.

**Rationale.** Each glyph's decision and drawing reach the agent together using the existing review comment attachment format. The same source image opens consistently on every device. Review images fit by default. The zoom label switches between Fit and 100%, where one source pixel occupies one display pixel. Mac image previews, comparisons and markup open in resizable windows. Zoom to ten times the fitted size (double-tap or double-click with the hand tool zooms to the spot and back) with the toolbar or a pinch. Two fingers navigate on touch devices without drawing. On Mac, use the trackpad to pan, the hand tool or middle button to drag, and Command-plus or Command-minus to zoom. The editor offers smoothed freehand, an eraser that removes whole marks, text labels (move, resize with the handle or the size buttons, edit, delete), numbered pins with notes (listed in the comment sent to the agent), rectangles, ellipses, arrows, and lines; one-tap Good (green, check), Bad (red, cross) and Note (blue, i) inks; Undo and Redo (Command-Z, Shift-Command-Z). Marks are drawn in image coordinates so zoom does not change their exported positions.

Review items may also declare a before image. Before/after comparison uses one review decision and offers a labeled before/after toggle, side-by-side, opacity overlay, and wipe views. Opening a marked-up comment shows its saved PNG, alongside the source file when the comment belongs to an image item.

Answered review questions collapse to their title and answer after saving. Expand one to see its options, images, and feedback or change its answer.
