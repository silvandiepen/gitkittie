---
id: TASKS-44
section: "§ 44"
title: "Updates inbox seen state"
date: 2026-11-29
status: accepted
---

# § 44. Updates inbox seen state

## Decision

An update is unseen until the user opens it or marks it seen. The inbox opens
on Unseen and also supports All and Seen views, with actions for individual
entries and selected entries. Select All applies to loaded entries matching
the current view and filters.

The inbox fetches three days with updates at a time, starting with the newest.
Older entries load at the end of the feed. A load button is available when
the current filters leave little to scroll. Project progress loads when expanded.

## Rationale

Seen marks live on the device alongside task read state. An entry is identified
by its board and file path, which keeps separate posts independent even when
their contents match. Reading and marking updates use local storage.
