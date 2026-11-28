---
id: TASKS-27
section: "§ 27"
title: "GitKittie Tasks onboarding (GITKITTIE-114)"
date: 2026-11-28
status: accepted
---

# § 27. GitKittie Tasks onboarding (GITKITTIE-114)

## Decision

Build onboarding around a GitHub-first experience. The primary action signs in with GitHub using the device authorization flow, with the user code copied to the clipboard and the verification page opened in a non-ephemeral `ASWebAuthenticationSession`. The session shares Safari cookies and passkeys, and closes when GitPont returns the token. Store credentials through GitPont's credential store. Request `repo` and `read:org` scopes.

Offer "Other Git provider…" for token-based providers and "Start without an account" for a board in a user-selected local folder. Keep the demo as a small link. GitLab OAuth/PKCE and Forgejo onboarding remain follow-up work.

New remote boards are repositories with a root README contract and one board folder. The initial lane choice defaults to To do, Doing, Done; offer the five-lane agent workflow as one selection. Include a welcome card. Board creation must write all template files in one Git commit and only add the repository to the sidebar after the commit succeeds. Existing repositories can be configured in place with "Set Up a Board Here".

Allow creation under the user's personal account or an organization where they can create repositories. Keep multiple-account support out of this onboarding.

## Scope notes

The no-account flow currently writes into an empty folder selected by the user. The iCloud Documents entitlement/container and later "Move to a Git Repository…" migration are deferred until the correct container is enabled in the developer portal. GitLab OAuth remains disabled with a clear configuration requirement until its public client ID is registered. Forgejo guided token setup is also deferred.

The short board README links to the full contract at `https://gitkittie.com/docs#tasks-boards`.
