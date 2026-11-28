---
id: TASKS-31
title: Offer instant review notifications once after adding a provider repo
date: 2026-11-28
status: accepted
---

# TASKS-31. Offer instant review notifications once after adding a provider repo

**Context.** GITKITTIE-130 adds an onboarding prompt for the instant review notifications introduced in PR #94. Both macOS and iOS share `GitKanbanKit` for notification registration and repo state.

**Decision.** When a provider repository is newly added, register this device for review pushes and offer the next available setup step once for that repository. Show the offer only while review notifications are enabled, system notifications are allowed, and registration reports that a GitHub App install or GitLab channel is needed. Persist dismissal per repository. Folder sources do not receive the offer.

**Rationale.** Registration and offer eligibility belong in the shared model so both apps use the same rules. Per-repository dismissal avoids repeating an offer after the user declines while allowing a newly added repository its own offer.

**Status.** Accepted.
