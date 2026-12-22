# GitKittie Shelf — Decisions

**Workers, D1 and R2 instead of a VPS or the Mac.** Nothing of ours to patch or restart, global,
free when idle. Accepts the Worker request limits, handled by multipart upload.

**Private R2 bucket, files only through the Worker.** One authorisation path (cookie, bearer or
signature) for everything; no public bucket URL to leak.

**Signed URLs for installd, not cookies.** `itms-services` fetches manifest and IPA without our
cookie. An HMAC over path and expiry with a Worker secret, one hour, and the manifest re-signs the
IPA URL, so a leaked page link dies quickly.

**Login links are spent by POST.** iMessage and mail scanners GET URLs; a GET that logged in would
burn the link before Sil taps it. The extra tap is the price. The spend is a single conditional
`UPDATE`, so two concurrent opens cannot both succeed.

**Tokens stored as SHA-256.** Tokens carry 256 random bits, so an unsalted fast hash is enough; a
database leak does not reveal a usable credential.

**Multipart through the Worker, sha256 verified server-side.** The CLI hashes the file, the Worker
re-hashes the assembled object with `DigestStream` and refuses a mismatch, so a truncated upload
never appears on the shelf.

**Server-rendered pages, no SPA.** The page is a list and two buttons. No build step, no client
script, fast on a phone.

**Visibility modelled now, served later.** `channels.visibility` exists so phase 3 needs no
migration of meaning; phase 1 serves only private.

**Dev Shelf untouched; dev-ship hook documented, not edited.** `tools/dev-ship` is Sil's; the old
shelf keeps working until the hook is switched.

**Sign-in link names the device, not the user.** There is one owner; devices are the unit of revoke.

**One address: shelf.hakobs.com.** A Worker custom domain (`routes` in `wrangler.jsonc`). Adding the route turns
`workers.dev` off, and that is kept: device cookies belong to one host, so a second address would only mean signing in
twice. Devices signed in on `workers.dev` before 2026-12-19 sign in again.

**Manage is a flag on a device, set only by the login link.** The Mac and phone apps manage the shelf, so a read-only device
would be useless for them, but a push token in a Keychain on every phone would be a bigger secret to lose. A manage device can
mint login links (devices, at most manage) and push tokens, as the app's Push tokens tab requires; that is the line: manage
cannot create a kind the shelf does not already hand out to Sil's own devices.

**Any signed-in device can add one more device.** Muler hands a new iPhone its DevShelf sign-in from the Mac (MULE-152). The Mac
asks for a link that works once and lives at most 5 minutes, instead of copying its own token: every device keeps its own
row, name and revoke. Such a link never carries `manage`.
A new link replaces the device's open one, and all devices without manage together can make 5 an hour, so a stolen device
cannot fill the shelf with new ones. Revoking a device does not revoke the devices it added; those are
listed separately, and the audit log says who made the link.

**Self-revoke needs `DELETE /me`.** Revoking by id refuses the caller's own token with a message, so a stray tap cannot lock the
device out; signing out is a separate, explicit call. The web shows Sign out instead of Revoke on this device's row.

**App sign-in is a JSON POST beside the cookie path**, with the same single conditional UPDATE, so a link works once whichever
path spends it. No apple-app-site-association: paste and QR cover it without an associated-domains entitlement.

**A small inline script on two pages**: the login page reads `navigator.maxTouchPoints`, and the invite result copies the link.
Everything else stays server-rendered; the QR is an SVG made in the Worker (qrcode-generator), nothing loads from a CDN.

**Retention lowers on the next push.** Saving a smaller number deletes nothing by itself.

**Open:** cleaning abandoned multipart uploads (R2 aborts incomplete uploads on its own after seven
days, `uploads` rows are not yet pruned); the new `@cloudflare/vitest-plugin` replaces
`vitest-pool-workers` and is what the tests use.
