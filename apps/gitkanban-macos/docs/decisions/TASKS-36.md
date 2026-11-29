---
id: TASKS-36
title: Read project-assets reviews during the in-board migration
date: 2026-11-29
status: accepted
---

# TASKS-36. Read project-assets reviews during the in-board migration

## Decision

The shared `silvandiepen/tasks` boards load their configured review folder and the corresponding legacy `<project>/review/` folder from `project-assets` through the same GitPont connection. When an ID occurs in both, the in-board request takes precedence. Assets, comments, decisions and annotations for a legacy-only request use the repository it came from. This fallback applies only to the shared Tasks repository.

## Context and rationale

GITKITTIE-026 moves reviews into each board. The Tasks root already sets `review_path: "review"`. Keeping both sources readable during the migration gives reviewers access to outstanding requests and preserves the board copy of newer decisions.

Use plain Git for this inventory. The three projects still in the inspected legacy Git tree hold 966 files and 841,014,997 bytes. Its largest file is 8,265,813 bytes, below [GitHub's single-file limit](https://docs.github.com/en/repositories/working-with-files/managing-large-files/about-large-files-on-github). Keeping these files as ordinary blobs lets the app read the same asset bytes through GitPont.

## Migration

Run from the GitKittie repository with a current Tasks checkout. The first command inventories a committed source snapshot, including files removed locally. The second copies and verifies missing request directories. `--ref` selects a different legacy commit and `--map OLD=BOARD` handles a renamed board. `--project NAME` limits the run to one or more named projects.

```sh
ruby scripts/migrate-board-reviews.rb ~/Projects ~/Repositories/tasks
ruby scripts/migrate-board-reviews.rb --apply ~/Projects ~/Repositories/tasks
```

The CLI leaves destination requests intact when their folders already exist and reports any mismatch. Reconcile those differences against the board's newer decisions before retiring the source. Verify the published Tasks revision, then remove the matching legacy directories through the project-assets workflow. Remove the fallback once the legacy ref is clear and the Arvik requests are visible from a Tasks checkout alone.

## Status

A read-only comparison of the two local HEAD trees found all 966 legacy paths already present in Tasks. Arvik had 887 files and 726,863,433 bytes, Malterra had 62 files and 84,514,124 bytes, and Messio had 17 files and 29,637,440 bytes. Of those, 940 blobs matched and 26 differed across 25 requests (25 manifests and one source-hash file). The dry run planned zero copies. These counts cover the local snapshot available to this run. The earlier 34-project inventory, published refs, and retirement of the legacy copies require owner verification.
