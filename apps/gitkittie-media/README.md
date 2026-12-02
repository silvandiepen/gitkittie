# GitKittie media store

A Cloudflare Worker and an R2 bucket that hold the large files a GitKittie product keeps out of a
git repo: content-addressed (by SHA-256), one folder per space, written and read with the space's
key. See [`AGENTS.md`](AGENTS.md) for the endpoints and rules.

## What it can see

Which space talks, the sizes and the times, and, plainly, **the bytes of every file it stores**:
there is no end-to-end encryption, so whoever runs the Cloudflare account can read them. It stores
only a hash of each space's key. File names stay in the repo's pointer files. Nothing is logged or
measured beyond what Cloudflare records for any Worker.

## Who can register

Only a GitKittie client: `POST /v1/spaces` needs the same `X-GitKanban-Client` proof as the relay,
and a client id may create 20 spaces a day.

## Deploy

Not run from here; Sil does it once.

1. Create the bucket in the account named in `wrangler.jsonc`: `npx wrangler r2 bucket create gitkittie-media`.
2. From this folder: `npx wrangler deploy` (or `npm run deploy`). There are no secrets to set.
3. Point the products at the Worker's URL in `.gitkanban/media.json` (`url`).
