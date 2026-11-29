---
id: TASKS-38
section: "§ 38"
title: "Share provider reads between Tasks and Agent Access"
date: 2026-11-29
status: accepted
---

# § 38. Share provider reads between Tasks and Agent Access

**Context.** GITKITTIE-157 measured about 300 GitHub requests per minute while one
agent polled through MCP. Each `list_cards` loaded the inherited and project
configuration, listed the lane folders and fetched each selected lane's text.
Each `get_card` repeated the shell load, then read the card and its attachment
listing. `list_boards` listed siblings in each added repository on every call.
The 240-second check listed cards for summaries when board notifications were
enabled, scanned for new boards and reread review configuration and requests.
Summary counts already came from file names. GitPont revalidated ETagged GETs,
but the app still sent each one and fetched lane text through a separate bulk
read. Review text revalidation also sent one request per review.

**Decision.** Share the provider read cache within a signed-in connection. Serve
agent reads within 45 seconds of validation from memory and combine overlapping
requests for the same resource. Report sidebar counts from existing summaries and
discover other boards through parent listings. A cold board still has to load its
configuration, listings and requested text. A burst on an open board can need two
additional reads for the first card's full text and its attachment listing.

Reuse GitPont's conditional GET behavior at the shared read cache boundary. The checkout's GitPont
directory-entry model does not expose blob SHAs, so use the lane listing ETag to
reuse its text and the review listing ETag to reuse its requests. A changed lane
can still require one bulk text download on GitHub. When a listing has no usable
validator, the existing text read path remains available.

Agent writes and outbox sends continue to read fresh data for write preparation
and conflict retries. Successful writes evict touched file responses, their
lane text and ancestor listings. The app refreshes through the same cache, so
an unchanged lane can retain its text after a write elsewhere on the board.

Charge each MCP client at most 30 provider-backed tool calls per rolling minute.
A cache-only tool call is free, and a multipart write can finish after admission.
The bridge identifies its session with `X-Tasks-Client`, the CLI uses its parent
process, and HTTP callers that omit the header share a legacy bucket. Log actual
provider HTTP attempts by app refresh, agent access, outbox and review inbox in
the debug log category `ProviderCalls`, including conditional requests.

**Rationale.** The same loaded data serves the app and agent polling. Validators
preserve remote freshness while avoiding repeated transfers. The write paths
keep their existing ordering and conflict behavior.

**Status.** Accepted. Package tests exercise the MCP dispatcher and real GitPont
provider against a counting HTTP edge. App builds and live provider traffic
measurements are outside local verification.
