# GitKittie media store — Agent Instructions

Read the root [`../../AGENTS.md`](../../AGENTS.md) first.

## What it is

A Cloudflare Worker over one R2 bucket (`gitkittie-media`, binding `MEDIA`) that holds the large
files (images, video, PDFs) a GitKittie product keeps out of a git repo. The repo holds a pointer
file instead, and `.gitkanban/media.json` says which store and space to ask (both contracts live in
`packages/gitkanban-core/src/media.ts`, with shared vectors in
`packages/gitkanban-core/tests/fixtures/media-pointer-vectors.json`).

- `POST /v1/spaces` creates a space and returns `{space, key}` (32 and 64 lowercase hex). It must
  carry the same client proof as the relay's `POST /channels` (`X-GitKanban-Client`, same
  `CLIENT_FAMILY`), no older or newer than five minutes.
- `PUT|GET|HEAD|DELETE /v1/spaces/:space/objects/:sha256` with `Authorization: Bearer <key>`. A
  PUT needs a `Content-Length` of at most 50 MB and a body whose SHA-256 is the path (R2 checks it
  with its `sha256` option); an object that exists is a no-op success.
- `GET /v1/spaces/:space/objects?cursor=` lists `{sha256,size,uploaded}` pages with a `next` cursor;
  `GET /v1/spaces/:space/usage` returns `{objects, bytes}`.
- 404 for an unknown space or object (the same body, so it never says which), 401 for a bad key.

## What it stores, and what it can see

- `spaces/<space>/meta.json`: the SHA-256 of the key (never the key) and the creation time.
- `spaces/<space>/objects/<sha256>`: the file's bytes and content type.
- `clients/<client id>/<day>/<space>`: empty markers that count creations for the rate limit.

**The store can read every byte it keeps.** There is no end-to-end encryption: whoever runs the
Cloudflare account can read the files. It also sees which space talks, sizes and times. It never
sees file names (pointers carry them inside the repo, not here), and it does not log keys,
contents or names. No analytics.

## Rules

- **Path segments are strict lowercase hex** (`SPACE`, `SHA256` in `src/index.ts`); anything else is
  404 so a space can never reach another through the path.
- **Compare key hashes in constant time** (`sameSecret`).
- **Only registered clients create spaces.** Creations are limited per client id and day
  (`CREATIONS_PER_DAY`) by counting marker objects: R2 has no atomic counter, so this stops loops
  and accidents, not an attacker who rotates ids. Use a Cloudflare rate limiting rule for that.
- `src/signature.ts` is a **copy** of the verifier in `apps/gitkanban-relay/src/signature.ts`
  (apps do not import each other). If the relay's scheme changes, change both.
- Never log or return keys, contents or names. Do not add analytics.

## Develop

```sh
npm run typecheck -w apps/gitkittie-media
npm test -w apps/gitkittie-media   # in-memory R2 stand-in, no network
```
