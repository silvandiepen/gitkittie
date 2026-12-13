---
id: TASKS-46
section: "§ 46"
title: "Calendar creation and the board toolbar"
date: 2026-11-29
status: accepted
---

# § 46. Calendar creation and the board toolbar

## Decision

A task created for a calendar date appears as soon as its local save succeeds.
For hosted boards, Tasks queues it using the known board files and validates
the number against the server when syncing. Calendar creations in the same
flush share the lookup, while each uses a conditional create where supported.
The outbox starts sending five seconds after the first queued edit so eligible
nearby edits can share a commit.

The separate GitHub Issues list and its toolbar button are retired. The
experiment in TASKS-37 was a read-only list and had no link to the board workflow.
