---
id: TASKS-35
title: Prepare task images before attaching them
date: 2026-11-28
status: accepted
---

# TASKS-35. Prepare task images before attaching them

## Decision

New task images are prepared at selection time: downsample to a 2048-pixel longest edge,
encode opaque images as JPEG at quality 0.8, and keep PNG only when its pixels contain
transparency. The app-group preference `gitkanban.keepOriginalImages` opts out for PNG and
JPEG input. Cropping is an explicit, reversible-before-save action in the native iOS crop
sheet and stores the selected region as a new image.

## Context

Screenshots and photos were attached at full size in the iOS picker and share flows. The
resulting files accumulated quickly in git-backed boards, and the image preview's Mark up
badge did not fit at the smallest Dynamic Type sizes.

## Rationale

A 2048-pixel edge retains enough detail for screenshots and ordinary phone photos while
reducing upload and repository size. JPEG is appropriate for opaque images; PNG preserves
transparent pixels. Keeping originals remains a user-controlled preference. Cropping stays
opt-in so the source image is not silently altered.

## Status

Accepted.
