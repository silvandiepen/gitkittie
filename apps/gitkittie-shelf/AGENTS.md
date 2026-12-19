# GitKittie Shelf — Agent Instructions

Read the root [`../../AGENTS.md`](../../AGENTS.md) first. Card: GITKITTIE-229.

## What it is

One Worker (`src/index.ts`, Hono) that stores, lists and serves dev/beta builds, with a
server-rendered mobile-first install page. D1 `gitkittie-shelf` for metadata, private R2 bucket
`gitkittie-shelf` for files. No other server exists; do not add one.

## Rules

- **Secrets are never stored or logged in clear.** Push tokens, device tokens and login links are
  random 256-bit values kept as SHA-256 hashes (`src/auth.ts`). Never print the push token; it
  lives in the Keychain (`app.gitkittie.shelf` / `push-token`) and `SHELF_TOKEN`.
- **The files bucket stays private.** No `r2.dev`, no public bucket domain. Files leave only through
  `/dl/…` and only with a valid HMAC signature (`src/signing.ts`).
- **A login link is spent by `POST`, never `GET`**, because chat apps and scanners fetch URLs.
  The spend is one conditional `UPDATE` (`redeemLoginLink`); keep it atomic.
- **Uploads are streamed** (`uploads.ts`): parts go straight into R2, the hash is computed with
  `DigestStream`. Never buffer a whole build in the Worker.
- **Retention never deletes the newest build** (`applyRetention` uses `OFFSET`). Keep it that way.
- Device tokens read; only push tokens write, delete, mint links or manage push tokens.
- A migration is a new numbered file in `migrations/`; never edit an applied one.
- The old Dev Shelf (`_appstore/tooling/dev-shelf.rb`) and `tools/dev-ship` are not ours to edit
  from here. Document the hook (README) and let Sil add it.
- Visibility (`channels.visibility`) is modelled but only `private` is served; public pages and
  feeds are phase 3.
- Per the root rule, no direct git-host calls: this app talks to no git host at all.

## Working on it

```sh
npm run typecheck -w @gitkittie/gitkittie-shelf
npm test -w @gitkittie/gitkittie-shelf
```

Tests run in workerd with real D1 and R2; do not replace them with hand-written fakes. Deploying
(`npm run deploy`) is Sil's call unless the task says otherwise.

## Layout

`src/index.ts` routes, pages, API · `src/auth.ts` tokens, cookies, login links, audit ·
`src/signing.ts` signed URLs · `src/uploads.ts` multipart push · `src/builds.ts` queries and
retention · `src/ui.ts` HTML · `cli/shelf.mjs` + `bin/shelf` the CLI · `scripts/bootstrap.sh` go-live.
