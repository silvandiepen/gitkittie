-- GitKittie Shelf, schema v1. Times are unix seconds. Secrets are stored as SHA-256 hex only.

CREATE TABLE apps (
  id          TEXT PRIMARY KEY,           -- slug, e.g. gitkittie-terminal
  name        TEXT NOT NULL,
  bundle_id   TEXT NOT NULL,
  platforms   TEXT NOT NULL,              -- comma list: ios,macos
  has_icon    INTEGER NOT NULL DEFAULT 0,
  created_at  INTEGER NOT NULL
);

CREATE TABLE channels (
  app         TEXT NOT NULL REFERENCES apps(id),
  name        TEXT NOT NULL CHECK (name IN ('dev', 'beta', 'release')),
  visibility  TEXT NOT NULL DEFAULT 'private' CHECK (visibility IN ('private', 'public')),
  PRIMARY KEY (app, name)
);

CREATE TABLE builds (
  id            TEXT PRIMARY KEY,         -- ULID: sorts by creation time
  app           TEXT NOT NULL REFERENCES apps(id),
  channel       TEXT NOT NULL,
  platform      TEXT NOT NULL CHECK (platform IN ('ios', 'macos')),
  version       TEXT NOT NULL,
  build_number  TEXT NOT NULL,
  bundle_id     TEXT NOT NULL,
  branch        TEXT,
  "commit"      TEXT,
  filename      TEXT NOT NULL,
  size          INTEGER NOT NULL,
  sha256        TEXT NOT NULL,
  r2_key        TEXT NOT NULL,
  created_at    INTEGER NOT NULL,
  created_by    TEXT,                     -- token id
  notes         TEXT
);
CREATE INDEX builds_lookup ON builds (app, channel, platform, id DESC);

CREATE TABLE tokens (
  id            TEXT PRIMARY KEY,
  name          TEXT NOT NULL,
  kind          TEXT NOT NULL CHECK (kind IN ('push', 'device')),
  sha256        TEXT NOT NULL UNIQUE,
  created_at    INTEGER NOT NULL,
  last_used_at  INTEGER,
  revoked_at    INTEGER
);

-- One-time links that turn into a device token.
CREATE TABLE login_links (
  id          TEXT PRIMARY KEY,
  sha256      TEXT NOT NULL UNIQUE,
  name        TEXT NOT NULL,              -- name of the device it will create
  created_by  TEXT,
  created_at  INTEGER NOT NULL,
  expires_at  INTEGER NOT NULL,
  used_at     INTEGER
);

-- Multipart uploads in flight. The R2 upload id never leaves the Worker's table.
CREATE TABLE uploads (
  id          TEXT PRIMARY KEY,
  app         TEXT NOT NULL,
  channel     TEXT NOT NULL,
  platform    TEXT NOT NULL,
  filename    TEXT NOT NULL,
  size        INTEGER NOT NULL,
  r2_key      TEXT NOT NULL,
  r2_upload   TEXT NOT NULL,
  created_by  TEXT,
  created_at  INTEGER NOT NULL
);

CREATE TABLE audit (
  id        INTEGER PRIMARY KEY AUTOINCREMENT,
  at        INTEGER NOT NULL,
  token_id  TEXT,
  action    TEXT NOT NULL,                -- push, delete, prune, login-link, login, token-create, token-revoke
  target    TEXT,
  detail    TEXT
);
