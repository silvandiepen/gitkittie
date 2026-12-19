# GitKittie Shelf (Apple app)

Read the root [`../../AGENTS.md`](../../AGENTS.md) first. Card: GITKITTIE-231. The server is
[`../gitkittie-shelf`](../gitkittie-shelf); this app is its Mac and iPhone/iPad client.

## What it is

One XcodeGen project (`project.yml`), two targets that compile the same `Sources/`: `ShelfMac` (macOS 14) and
`ShelfMobile` (iOS 17, iPhone and iPad). Bundle id `app.hakobs.gitkittie.shelf`, display name "Shelf", team
`38MGF83L2L`. SwiftUI, `@Observable`, one `AppModel`. It talks only to the Shelf API; it talks to no git host.

## Rules

- **The device token is a Keychain item** (`TokenStore`, not synchronised, this device only). Never put it in
  `UserDefaults`, a file or a log. Only the server URL is a preference.
- **No mock data.** Every list comes from the real API; empty states say what is missing.
- **Availability is one pure function** (`Support/Availability.swift`), the twin of the server's
  `src/availability.ts`. Change both together; both have tests. Views render what it says, they do not decide.
- A login link is spent by `POST /api/v1/login/:secret/token`, never a GET (`LoginLink`, `ShelfClient.signIn`).
- Sign-out is `DELETE /api/v1/me` then Keychain delete; if the server cannot be reached the token is kept.
- Services (`Services/`, `Models/`, `Support/`) import no SwiftUI except where a view needs it (`QRCodeView`).
- Never hand-edit the generated `.xcodeproj`; edit `project.yml` and run `xcodegen generate`.
- The icon is drawn by `scripts/generate-icons.py`; edit that, not the PNGs.

## Build and test

```sh
cd apps/gitkittie-shelf-apple && xcodegen generate
xcodebuild -project Shelf.xcodeproj -scheme ShelfMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO test
xcodebuild -project Shelf.xcodeproj -scheme ShelfMobile -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

Signed Debug build of the Mac app: add `DEVELOPMENT_TEAM=38MGF83L2L -allowProvisioningUpdates` and drop
`CODE_SIGNING_ALLOWED=NO`. Debug builds use the `AppIconDev` icon (DEV ribbon).

## Layout

`Sources/ShelfApp.swift` entry · `AppModel.swift` state · `Models/` API types · `Services/ShelfClient.swift`
HTTP, `TokenStore.swift` Keychain · `Support/` availability, login link parsing, formatting · `Views/` one file per tab ·
`Tests/` swift-testing for the pure logic.
