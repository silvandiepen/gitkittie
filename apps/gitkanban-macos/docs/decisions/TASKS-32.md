---
id: TASKS-32
title: Sort cards by custom scalar metadata per board
date: 2026-11-28
status: accepted
---

# TASKS-32. Sort cards by custom scalar metadata per board

## Decision

Keep the existing standard card sorts and add ascending and descending choices for scalar,
non-contract frontmatter fields found on the loaded board. Preserve YAML scalar types in the
shared card model so numbers and dates sort by value; strings use localized natural ordering,
and cards without a value sort last in either direction. Equal values retain board order.

Persist the selected sort per board in the shared app-group defaults. Existing installations may
use the prior global sort as a one-time fallback when opening a board with no saved preference;
subsequent board changes default independently to Board Order.

## Context

GITKITTIE-011 asks for ordering by selected metadata. The shared Markdown board parser previously
discarded frontmatter fields outside the common task contract, and a single global preference
would make one board's custom field selection leak into other boards.

## Rationale

Metadata remains board-defined and additive, without inventing a shared schema or writing sort
state into repository files. Type-preserving scalar values make numeric estimates and dates useful
sort keys while preserving existing behavior for contract fields.

## Status

Accepted with GITKITTIE-011.
