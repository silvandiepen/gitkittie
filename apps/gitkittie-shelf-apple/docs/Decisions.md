# Shelf app — Decisions

**One project, two targets, shared `Sources/`.** The UI is the same list-and-form app on both; the platform differences
(sidebar vs tabs, camera scan, popover vs sheet) are `#if os` at the edge. Bundle id is shared so the two are one app on
a Mac that runs iOS apps.

**Login by pasted link or QR, no universal link.** An apple-app-site-association file needs the associated-domains
entitlement and a provisioning profile that includes it, and the Worker would then have to serve it; paste and scan work
today. Revisit when the app ships beyond Sil's devices.

**Token spend is a POST returning JSON.** The cookie path stays for browsers; the app gets the same single-use rules from
`POST /api/v1/login/:secret/token`, so a chat app previewing the link cannot burn it.

**Server URL change signs out.** A token belongs to one server. Keeping it would send it to a host it was not issued for.

**Sign out revokes first.** If the server cannot be reached the token stays on the device, so there is never a live token
that no device holds.

**Availability mirrored, not fetched.** The server has the same function for its web pages; the app knows its platform at
compile time, so it decides locally and the API stays platform-neutral.

**The platform the app sends at sign-in is stored on the device record**, so the Devices list and the web pages know what
each device is.

**Swift 6 language mode.** New code; no `@unchecked Sendable`.

**Icon.** A new amber tile in the Terminal icon's family style (white card, offset dark shadow, light glyph: books on a
shelf), drawn by `scripts/generate-icons.py` with Pillow. Debug builds use the same art with the DEV ribbon.

**Theme.** `swift/GitKittieUI/Theme.swift` is compiled in, as the Terminal app does, for the shared navy surfaces and accent.

**macOS sandbox on.** Outgoing network only; the Keychain item is in the app's own access group.
