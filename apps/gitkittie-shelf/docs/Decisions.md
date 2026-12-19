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

**Open:** cleaning abandoned multipart uploads (R2 aborts incomplete uploads on its own after seven
days, `uploads` rows are not yet pruned); the new `@cloudflare/vitest-plugin` replaces
`vitest-pool-workers` and is what the tests use.
