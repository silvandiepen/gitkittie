---
id: TASKS-42
section: "§ 42"
title: "Consistent Mac toolbar controls"
date: 2026-11-29
status: accepted
---

# § 42. Consistent Mac toolbar controls

## Decision

Tasks draws the wordmark, sidebar toggle, and board controls with its own SwiftUI
styles inside the native window toolbar. On macOS 26 and later these items opt
out of the system toolbar background.

## Context

The same Tasks build displayed different toolbar treatments on macOS Tahoe and
macOS Golden Gate. The preferred reference is the flatter Tahoe toolbar.

## Rationale

Tasks can keep its controls visually consistent while SwiftUI and macOS handle
window layout, navigation and window controls.
