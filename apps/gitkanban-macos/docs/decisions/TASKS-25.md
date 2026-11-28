---
id: TASKS-25
section: "§ 25"
title: "Make agent access robust"
date: 2026-11-28
status: accepted
---

# § 25. Make agent access robust

## Decision

Agent board review reads use a short-lived parsed-request cache. Review writes validate the request before changing files. Debug builds use a separate agent port, and the local MCP server fails clearly if another process already owns its port. In-process writes are serialized across the complete read/modify/write operation. Provider write conflicts remain explicit retryable errors rather than being replayed against stale data.

## Context

The Tasks agent access path has had concurrent-write conflicts, slow review listing, ambiguous server ownership, and review requests that the UI cannot safely display. Changes are confined to the shared Swift packages and the existing Agent Access UI/bridge. App builds are not run because disk space is limited; package tests are the verification path.

## Consequences

This favors correctness and clear failures over pretending a write landed. A brief read cache reduces repeated review-list calls without hiding changes for long.
