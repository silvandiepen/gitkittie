---
id: TASKS-50
title: One shared AI key store for every GitKittie app (GitKittie Network, phase 1)
date: 2026-12-19
status: accepted
---

# TASKS-50. One shared AI key store for every GitKittie app (GitKittie Network, phase 1)

**Context.** GITKITTIE-226. Terminal (now Agents) kept an OpenAI key (and, on its dictation branch, an Anthropic key) in items of its own, and Tasks kept its AI key in plain text in UserDefaults. A person typed the same key once per app and once per device. The network design has no main server: what the apps share lives in iCloud Keychain on the person's own devices. Phase 1 is AI keys only.

**Decision.** `GitKittieNetworkKeys` (`swift/GitKittieKit`, its own library product with no dependencies) owns one generic-password item per provider (`openai`, `anthropic`, `gemini`): synchronizable, in the keychain access group `38MGF83L2L.app.hakobs.gitkittie.shared`, in the data protection keychain on macOS, accessible after first unlock. Keys are never logged. A build that cannot write to the group (the keychain answers `errSecMissingEntitlement`) keeps the key in its own keychain, on that device only, and reports `thisDeviceOnly`; settings then say "This device only" instead of "Shared with all GitKittie apps on your devices (iCloud Keychain)". A key saved device-only is promoted into the group the first time a build that can write there runs. An app's old item (Terminal's prompt key, Tasks' UserDefaults entry) is copied in on first use when the store has no key for that provider, read back, and only then deleted. Tasks keeps one key slot per AIPont provider and shows the key of the provider that is picked. Entitlement: `keychain-access-groups = $(AppIdentifierPrefix)app.hakobs.gitkittie.shared` on Tasks Mac and iOS (app, share and action extensions) and Terminal iOS.

**Signing.** The team's iOS profiles and the Tasks Mac profile carry `keychain-access-groups: 38MGF83L2L.*`, so the group is allowed for Tasks (Mac and iOS) and Terminal iOS with no portal change. Terminal Mac is a Developer ID build with no provisioning profile. Checked by signing a probe app with the Developer ID identity: with `keychain-access-groups` and no profile the process is killed at launch; with only `com.apple.security.application-groups` the data protection keychain answers -34018. So Terminal Mac cannot use the group yet, carries no such entitlement, and keeps its keys on this device. To enable it, Sil creates a Developer ID provisioning profile for `app.hakobs.gitkittie.terminal` with Keychain Sharing, embeds it in the Mac build, and adds the entitlement. `tools/dev-ship` builds Terminal iOS with `CODE_SIGN_ENTITLEMENTS=` (empty), which strips every entitlement, so a dev-shelf Terminal iOS build is also "This device only" until that override is narrowed.

**Rationale.** The person's keychain is already the sync layer they trust, so the network needs no server and no account. A shared item beats copying keys between apps: one edit or removal reaches every app. The fallback keeps every build working, and says honestly when it is not shared.

**Status.** Accepted. Keychain tests run unsigned, so the shared-group path itself (a signed app writing to the group and a second app reading it) is checked on a signed build, not in `swift test`. Terminal's Anthropic key (`TerminalAnthropicKey`, on the dictation branch) moves to the store when that branch merges.
