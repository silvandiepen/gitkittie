---
id: TASKS-23
section: "§ 23"
title: Agent updates use append-only per-entry board files
date: 2026-11-28
status: accepted
---

# § 23. Agent updates use append-only per-entry board files

**Context.** Agents need a shared progress feed across boards, and board repositories already
sync arbitrary files through the same sources as cards and Reviews. Multiple agents may report
at once, so a shared daily file would need a read/modify/write merge that existing sources cannot
guarantee.

**Decision.** Store each update as one JSON file at
`<board>/updates/<YYYY-MM-DD>/<timestamp>-<unique-id>.json`. The file carries its timestamp,
agent, optional card id, kind (`progress`, `question`, `done`, `blocked`), text, and optional Review
request id. An update is immutable after creation; a unique path lets concurrent appends coexist.
The `post_update` MCP tool and `tasks update-post` CLI command write through the board source.
Questions also create one Review question and link its request id from the update, so answers stay
in the existing Reviews workflow. Notifications are limited to question and blocked updates and
use the existing notification settings.

**Rationale.** Per-entry files avoid file-level write conflicts for Git-backed boards and do not
need a new sync mechanism or a conflict-resolution protocol. JSON keeps each entry reliably
machine-readable while remaining inspectable in a normal repository.

**Status.** Accepted. Update parsing, ordering, filtering, unique append paths, and MCP/CLI mapping
are covered by package tests. App builds remain a CI check when disk space permits.
