---
id: TASKS-41
section: "§ 41"
title: "Writing tools, review completion and provider quota"
date: 2026-11-29
status: accepted
---

# § 41. Writing tools, review completion and provider quota

Writing tools are on by default, with separate Dictate and Enhance preferences in AI Settings.
Enhance only sends the current draft when requested. It uses the configured model or Apple
Intelligence when available without an API key. The rewritten draft remains editable and can
be undone.

For review comments and image annotations, Enhance edits the reviewer’s words
as feedback addressed to the person doing the work. A rewrite that changes web
links or introduces an image placeholder leaves the original draft in place.

The Reviews inbox briefly confirms completion after the last successful decision or answer.
Completion closes the review UI. The request stays on the board with its decisions for the
agent to handle.

The inbox refresh updates the open board’s copy of the request. If a completed
request gets more entries, Waiting shows the new work. During an active review,
matching additions appear and the entry the reviewer just answered stays put.

Tasks pauses outgoing provider traffic when the REST core headers report 250 calls or fewer
remaining until reset. This leaves capacity for other apps and devices on the account. A
provider rate limit while reading a README propagates as a rate limit so the app can retain
the previous board state. Post grouped Updates at milestones and wait through rate limits.

The task form stays open until its write is saved. Provider writes use the existing durable
outbox. A short send window allows four or more independent text writes to share a commit
when the provider supports it. Review decisions keep their version checks. Agent updates
can be posted in the same commit and do not trigger a task-board reload. The Updates screen
uses lane listings for counts and keeps its last results if a board cannot be refreshed.

Updates use the shared navy list and show a title and short summary. Optional Markdown and
images open in the detail sheet. Existing updates keep their text. Images are stored beside
the update, and the feed only fetches them when the reader opens the detail.
