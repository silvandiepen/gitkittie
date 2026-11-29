---
id: TASKS-37
title: Start GitHub Issues as a cached read-only source
date: 2026-11-29
status: accepted
---

# TASKS-37. Start GitHub Issues as a cached read-only source

## Decision

The first slice gives the macOS board an on-demand, read-only issue list for the active repository when its GitPont provider advertises issue listing. Rows show issue number, title, state, and labels with a link to the issue. GitPont owns issue identity, pagination, and conditional HTTP revalidation. GitHub's [issues endpoint](https://docs.github.com/en/rest/issues/issues#list-repository-issues) returns pull requests in the same response, so GitPont filters those out before returning a page.

## Rationale

The app requests the first page at most once per minute after a successful load. It loads subsequent pages only on request. Loaded rows stay visible for that session if a refresh fails, and the user can retry. The Issues view sits outside board refresh and live-update polling. Lane mapping, editing, and iOS presentation remain later slices of GITKITTIE-020.

## Status

The app stays on GitPont master. The Issues integration is a separate commit behind `GITPONT_ISSUES`. Merge [GitPont #13](https://github.com/silvandiepen/git-pont/pull/13), which replaces #12, and advance `swift/GitKanbanKit/Package.resolved` on master. Then remove the matching guards in GitKanbanKit and the macOS app to enable the list, and validate the native flow.

## Rollout

2026-11-29: GitPont #13 merged (697617a, with a fix for pull-request markers whose `merged_at` is null). `Package.resolved` advanced and the `GITPONT_ISSUES` guards removed: the read-only Issues list is on.
