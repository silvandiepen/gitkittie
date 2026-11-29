---
id: TASKS-33
title: Wake the app to drain the shared iOS outbox
date: 2026-11-28
status: accepted
---

# TASKS-33. Wake the app to drain the shared iOS outbox

## Decision

The iOS share extension persists card and attachment writes to the existing App Group outbox,
then submits the app's background refresh request (`app.hakobs.gitkanban.sync`, a
`BGAppRefreshTaskRequest`) so the host app can reconcile and drain that durable queue after the
extension ends. It is an app refresh, not a processing task, because the app handles it with
SwiftUI's `.backgroundTask(.appRefresh:)`, which has no processing variant; registering a
processing task through UIKit for the same identifier as well would crash at launch. The extension also makes its existing
best-effort immediate send while its execution window remains available. Background scheduling is
opportunistic; the app must continue to flush on launch, foreground and network recovery.

Do not claim a background URLSession transfer until GitPont exposes a durable transfer operation
that can preserve outbox ordering and report completion back to the host app. A provider request
must remain inside GitPont.

## Context

GITKITTIE-024 requires a share to finish after the sheet closes. Writes already survive the
extension in the shared outbox, but a short extension execution window alone cannot guarantee
delivery. The current GitPont source owns provider operations, so the extension cannot safely
reconstruct provider requests or upload URLs itself.

## Rationale

Scheduling the refresh uses the existing app-owned outbox and provider transport and does not
duplicate host-specific networking. iOS controls when the refresh runs, so physical-device
verification is still needed and this mechanism does not promise delivery within a fixed minute.

## Status

Accepted for the durable wake-up and retry path; a GitPont background-transfer API and cellular
acceptance verification remain follow-up work under GITKITTIE-024.
