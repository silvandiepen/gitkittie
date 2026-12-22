# GitKittie Shelf — Architecture

## Shape

```
shelf CLI / agents ──Bearer push token──┐
iPhone / Mac ──device cookie────────────┼──▶  Worker `gitkittie-shelf` (Hono)  ──▶  D1  (metadata)
installd / downloads ──signed URL───────┘            │                          └─▶  R2  (files, private)
```

The Worker is the manager, the API and the web server. There is no VPS, no tunnel and no other
process of ours.

## Why Workers and not a VPS

The Dev Shelf is a launchd agent on one Mac behind Tailscale: when that Mac sleeps, is away or the
agent dies, nobody can install. A VPS would only move the problem to a machine we must patch,
monitor and restart. Workers, D1 and R2 are run by Cloudflare, are global, and cost nothing to keep
idle; there is no server of ours to fall over. The trade is the Worker limits (about 100 MB per
request body, CPU time per request), which the upload design below absorbs.

## Data (D1, `migrations/`)

`apps` (slug id, name, bundle id, platforms) · `channels` (app + `dev|beta|release`, visibility
`private|public`) · `builds` (ULID id, app, channel, platform, version, build number, bundle id,
branch, commit, filename, size, sha256, R2 key, created_at/by, notes) · `tokens` (push or device,
SHA-256 only, `manage`, `platform`, last used, revoked) · `retention_settings` (app + channel override) · `login_links` (hash, device name, expiry, used_at) · `uploads`
(multipart uploads in flight) · `audit` (push, delete, prune, login-link, login, token changes).

Files are R2 objects at `builds/<app>/<channel>/<platform>/<build id>/<file>`; icons at
`icons/<app>.png`.

## Auth

- **Push token** (`shelf_push_…`, bearer): CLI and agents. Full access. The first one is created by
  `scripts/bootstrap.sh` (hash inserted into D1, token into the Keychain).
- **Device token** (`shelf_dev_…`): Sil's phones and Macs. Read access, plus management when its login link said `manage` (migration 0002; older devices stay read-only). The platform it signed in from (`ios`, `macos`, `other`) is recorded: from the app's request, or from the browser's User-Agent plus `navigator.maxTouchPoints` (an iPad on desktop-class Safari reports a Mac UA; touch tells them apart). Held as an HttpOnly, Secure,
  SameSite=Lax cookie for one year, or sent as a bearer by the in-app update bar (phase 2).
  Obtained through a **login link**: `shelf login-link --name "iPhone 18"` creates a single-use
  link (15 minutes by default, configurable up to 7 days; at most 5 minutes when a device without `manage` makes it). Opening it shows a button; the POST spends
  it and sets the cookie. Devices are listed and revocable on `/devices` and with `shelf revoke`.
- **Signed URLs**: `installd` fetches the itms-services manifest and the IPA without cookies, so
  `/dl/<build>/manifest.plist` and `/dl/<build>/<file>` carry `exp` and an HMAC-SHA256 of
  `path + exp` keyed with the `URL_SIGNING_KEY` secret. Default lifetime one hour. The manifest
  embeds a freshly signed IPA URL. Range requests are served for resumed downloads.

## Upload

`POST /uploads` (opens an R2 multipart upload, returns the part size, 50 MB) → `PUT
/uploads/:id/parts/:n` for each part (request body piped straight to R2) → `POST
/uploads/:id/complete` (assembles, hashes the object with a streaming digest, compares size and
SHA-256 with what the CLI declared, deletes the object on mismatch, then writes app, channel and
build rows in one batch). Parts stay under the Worker request limit; nothing is buffered.

## Retention

After each registration the newest N builds (the app + channel setting in `retention_settings`, else `RETENTION_KEEP`, default 10) per app + channel +
platform are kept; older ones are deleted from R2 and D1 and audited. `OFFSET N` means the newest
build can never be selected.

## Per-device availability

Every device sees every app and build. `availability(viewer, build)`: same platform is the normal action; an iOS build on a Mac
is secondary ("iPhone & iPad app", QR of the signed install link, Download .ipa); a macOS build on an iPhone or iPad is greyed
out with no action. The viewer is the platform recorded on the device token; a push token or unknown viewer gets the normal
action everywhere.

## Web and phases

Server-rendered HTML from template strings, one inline stylesheet, no client script, dark and
light from the system setting. Phase 1 (this): private shelf, CLI, install and download. Phase 2:
in-app update bar using a device token against `latest`. Phase 3: public channels, pages and feeds
(`channels.visibility` is already modelled), custom domain.
