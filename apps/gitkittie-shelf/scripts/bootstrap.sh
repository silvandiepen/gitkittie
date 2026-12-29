#!/bin/zsh
# One-off go-live for a fresh Cloudflare account (see README.md). Safe to re-run: each step skips
# what exists. Nothing secret is printed or written to disk.
#
#   1. migrations applied to the remote D1 database
#   2. deploy
#   3. URL_SIGNING_KEY Worker secret, from 32 random bytes (only when not set yet)
#   4. the first push token: its SHA-256 goes into D1, the token itself into the login Keychain
set -euo pipefail
cd "${0:A:h}/.."
export CLOUDFLARE_ACCOUNT_ID="${CLOUDFLARE_ACCOUNT_ID:-8cef251b5fdcf6c6f63db98b7aa49f9a}"

npx wrangler d1 migrations apply gitkittie-shelf --remote
npx wrangler deploy

if ! npx wrangler secret list 2>/dev/null | grep -q URL_SIGNING_KEY; then
  openssl rand -base64 32 | npx wrangler secret put URL_SIGNING_KEY
fi

if security find-generic-password -s app.gitkittie.shelf -a push-token >/dev/null 2>&1; then
  echo "A push token is already in the Keychain; not creating another."
else
  token="shelf_push_$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n')"
  hash=$(printf %s "$token" | shasum -a 256 | cut -d' ' -f1)
  npx wrangler d1 execute gitkittie-shelf --remote --command \
    "INSERT INTO tokens (id, name, kind, sha256, created_at) VALUES ('BOOTSTRAP$(openssl rand -hex 6 | tr a-f A-F)', 'bootstrap (this Mac)', 'push', '$hash', $(date +%s))"
  security add-generic-password -s app.gitkittie.shelf -a push-token -w "$token"
  echo "Push token stored in the Keychain (app.gitkittie.shelf / push-token)."
fi
