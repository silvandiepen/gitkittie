# Shelf (Mac, iPhone, iPad)

The client for [GitKittie Shelf](../gitkittie-shelf), where development builds live. Sign in with a login link, browse the
builds, install them, and manage devices, push tokens and retention without the CLI.

1. Make a link: `shelf login-link --name "MacBook Pro" --manage` (or Add device in the app or on the web).
2. Open Shelf, paste the link (Mac and iPhone) or scan its QR code (iPhone), tap Sign in.

Tabs: Builds, Devices, Push tokens, Settings. Devices and Push tokens need a device that may manage the shelf.
Every device sees every app and build; builds for another platform are marked, see [docs/Features.md](docs/Features.md).

Build: see [AGENTS.md](AGENTS.md).
