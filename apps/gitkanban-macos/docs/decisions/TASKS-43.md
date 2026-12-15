---
id: TASKS-43
section: "§ 43"
title: "Updates feed and reading view"
date: 2026-11-29
status: accepted
---

# § 43. Updates feed and reading view

## Decision

The shared Updates feed groups entries by local date and shows their status,
title, summary and attribution. Filtering is available from one menu. Project
progress starts collapsed. Selecting an entry opens a reading view in the same
pane, with a back action that preserves the feed position and filters.

## Rationale

Updates are the primary content. A readable column gives longer Markdown and
images room to render on both desktop and mobile. Attachments still load only
when their update is opened.
