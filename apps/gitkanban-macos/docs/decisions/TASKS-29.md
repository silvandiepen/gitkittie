---
id: TASKS-29
title: Batch agent review handling and retry moved branch commits
date: 2026-11-28
status: accepted
---

# TASKS-29. Batch agent review handling and retry moved branch commits

## Decision

Review creation or adding a round writes uploaded files and the review document in one
multi-file commit when the source supports it. A source without multi-file commits keeps the
existing sequential fallback. An agent may also handle several already-decided entries from one
review request in one operation. The app validates the whole set before changing the request,
applies every handled marker to the same in-memory text, and writes that review file once. When
the batch finishes the request, removal is also batched where supported. Single-item handling
remains available for recording an approved file's destination.

For GitPont's GitHub multi-file commit path, a non-fast-forward response while updating the branch
ref causes the commit to be rebuilt from the latest branch head and retried up to three total
attempts. Only the ref update conflict is retried. A failed retry never forces the branch; after
the limit, the caller receives a clear error and can retry the still-pending operation.

## Context

PR #106 adds an in-app gate that serializes MCP write calls, but one call per review entry still
creates one remote write per entry. Remote multi-file commits can also lose a race after reading
the branch head and building a tree.

## Rationale

One validated write avoids exposing a partially handled review batch and reduces commits for a
request with many entries. Batched review creation also groups the assets and their metadata so
other writers see one complete request. Rebuilding from the current branch head preserves commits
made by other devices or agents; a small retry limit prevents an unbounded loop under sustained
contention.

## Status

Accepted with GITKITTIE-102.
