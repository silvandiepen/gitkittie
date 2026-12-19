# GitKittie Shelf

Where development and beta builds of the GitKittie apps live, and where Sil installs them from.
One Cloudflare Worker is the manager, the API and the web server: D1 holds the metadata, a private
R2 bucket holds the files. It replaces the Dev Shelf (`_appstore/tooling/dev-shelf.rb`) once the
`dev-ship` hook points here; the old one stays untouched until then.

- Live: https://gitkittie-shelf.vandipyan.workers.dev (workers.dev for now, custom domain later)
- Cloudflare account: the main one (`me@sil.mt`), same as `gitkanban-relay`.
- Resources: Worker `gitkittie-shelf`, D1 `gitkittie-shelf`, R2 bucket `gitkittie-shelf` (private).

## Use it

```sh
export SHELF_URL=https://gitkittie-shelf.vandipyan.workers.dev   # or ~/.config/gitkittie-shelf/config.json {"url": "…"}
# the push token comes from the Keychain (app.gitkittie.shelf / push-token) or SHELF_TOKEN

bin/shelf push App.ipa --app gitkittie-terminal --channel dev --branch ship/terminal-75 --commit 6863253
bin/shelf login-link --name "iPhone 18" [--ttl 24h]   # open the URL on the device, tap "Sign in"
bin/shelf apps | builds <app> | delete <build-id> | tokens | revoke <id> | new-token --name CI
```

`push` reads bundle id, version, build number and display name from the IPA's `Info.plist`
(a `.zip` is treated as a macOS app and read from `*.app/Contents/Info.plist`), uploads in parts of
at most 50 MB, and the Worker checks size and SHA-256 before it registers the build.

### Hooking up dev-ship

`tools/dev-ship` is Sil's. Where it now calls `dev-shelf.rb import <key> <ipa> --branch B --commit C`,
the replacement is one line:

```sh
apps/gitkittie-shelf/bin/shelf push "$ipa" --app "$key" --channel dev --branch "$branch" --commit "$commit"
```

The app key is the shelf's app id (`gitkittie-terminal`, `gitkanban`, …); an app is created on its
first push.

## Develop

```sh
npm run typecheck -w @gitkittie/gitkittie-shelf
npm test -w @gitkittie/gitkittie-shelf     # vitest in workerd with real D1 and R2 (miniflare)
npm run dev -w @gitkittie/gitkittie-shelf  # wrangler dev; needs .dev.vars with URL_SIGNING_KEY=<anything>
```

## Go live on a fresh account

`scripts/bootstrap.sh` applies the migrations remotely, deploys, sets the `URL_SIGNING_KEY` secret
from 32 random bytes and plants the first push token (its hash in D1, the token in the login
Keychain). It prints no secret. Later deploys are `npm run deploy` (and `npm run migrate:remote`
when a migration was added).

## API (`/api/v1`)

Auth is `Authorization: Bearer <push or device token>` or the device cookie. Push tokens may do
everything; devices may read.

| | |
|---|---|
| `GET /apps` | apps with their latest build per channel/platform |
| `GET /apps/:app/builds?channel&platform&limit` | builds, each with signed `download_url` (and `install_url` on iOS) |
| `GET /apps/:app/channels/:channel/latest?platform=ios` | latest build: version, build, branch, commit, notes, sha256, `install_url`, `download_url` |
| `GET /builds/:id`, `DELETE /builds/:id` | one build; delete (push) |
| `POST /uploads`, `PUT /uploads/:id/parts/:n`, `POST /uploads/:id/complete`, `DELETE /uploads/:id` | the push flow (push) |
| `PUT /apps/:app/icon` | PNG icon (push) |
| `POST /login-links` | `{name, ttl_seconds}` (default 900, max 7 days) (push) |
| `GET /tokens`, `POST /tokens`, `DELETE /tokens/:id`, `GET /devices` | tokens and devices |
| `GET /me` | who this credential is |

Outside the API: `/` and `/apps/:app` (pages), `/devices`, `/login/:secret`, and
`/dl/:build/manifest.plist` and `/dl/:build/<file>`, which are authorised by an HMAC signature in
the query string (default lifetime one hour, `SIGNED_URL_TTL`).

See [AGENTS.md](AGENTS.md) for the rules and [docs/Architecture.md](docs/Architecture.md) for why it is built this way.
