---
id: TASKS-34
section: "§ 34"
title: "Keep Tasks available through provider API limits (GITKITTIE-156)"
date: 2026-11-28
status: accepted
---

# § 34. Keep Tasks available through provider API limits (GITKITTIE-156)

**Context.** GitHub's primary REST limit returns 403 with `X-RateLimit-Remaining: 0` and an
epoch `X-RateLimit-Reset`; secondary limits can return `Retry-After` or 429. Treating the
primary 403 as a permission error prevented the shared read cache from serving the board.

**Decisions.**

- GitPont owns provider-specific rate-limit recognition and carries both reset time and
  retry delay in a provider-neutral error. GitLab's `RateLimit-Reset` and 429 use the same
  representation.
- GitKanbanKit leaves the durable read cache in the source path, keeps an already loaded
  board on screen, reports the localized reset time, pauses outbox sends, and reopens the
  board and flushes queued writes when the reset arrives.
- GitHub GET responses with ETags are revalidated using `If-None-Match`; a 304 is decoded
  from the last response body. Non-GET requests are not cached.

**Rationale.** Rate limiting is temporary availability, not a permission refusal. Preserving
the provider error type lets the existing cache and outbox distinguish it without changing
their behavior for authentication or authorization errors.

**Status.** Accepted. App builds and runtime background scheduling are left to CI/device
verification; see GITKITTIE-156 Handoff for the exact tests and dependency gate.
