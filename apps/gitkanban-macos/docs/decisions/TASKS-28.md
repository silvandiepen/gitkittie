---
id: TASKS-28
section: "§ 28"
title: Open browser checks in Safari or Chrome at the exact viewport
date: 2026-11-28
status: accepted
---

# § 28. Open browser checks at the exact viewport

**Context.** GITKITTIE-129's `browser-sizing` answer selected AppleScript. The existing in-app
Check in Browser window (GITKITTIE-135 / PR #98) remains the default because it can force the
appearance and user agent that a check requests.

**Decision.** On macOS, a review check can be opened in a new Safari or Chrome window at its exact
CSS viewport. The app measures the browser's outer-to-inner chrome difference in the page and
corrects the window bounds repeatedly until the viewport reaches the requested width and height.
The new browser follows the system color scheme; a site may override it with a query parameter.
Tasks does not emulate light or dark in Safari/Chrome. “Default Browser” is offered only when
Launch Services identifies Safari or Chrome as the handler. Firefox and other default browsers
are unsupported; users can choose Safari or Chrome explicitly instead.

Apple Events automation requires the app entitlement, a usage description, and temporary
exceptions for Safari and Chrome because Tasks is sandboxed. The app reports missing browsers
and explains how to grant Automation access in System Settings ▸ Privacy & Security ▸ Automation.

**App Store risk.** Apple may reject the temporary Apple Events exceptions or ask for a narrower
entitlement/use case during review. The feature depends on those exceptions to control third-party
browser windows. If review rejects them, remove the external-browser feature or seek Apple's
guidance; do not silently fall back to unsized windows while claiming exact sizing.

**Rationale.** AppleScript is the chosen mechanism from the review answer, while browser-side
measurement handles title bars, toolbars, and other chrome without a hard-coded estimate. Script
generation and viewport-to-frame maths are unit-tested; scripts are never run against a real
browser by tests.

**Status.** Accepted.
