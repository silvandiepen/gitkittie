-- GitKittie Shelf, schema v2: devices that may manage, the platform a device signed in from, and
-- per-app retention. Existing devices keep read-only access (manage defaults to 0).

ALTER TABLE tokens ADD COLUMN manage INTEGER NOT NULL DEFAULT 0;
ALTER TABLE tokens ADD COLUMN platform TEXT;            -- ios | macos | other, set at sign-in (devices only)

-- A login link carries the manage flag over to the device it creates.
ALTER TABLE login_links ADD COLUMN manage INTEGER NOT NULL DEFAULT 0;

-- Newest builds kept per platform for one app + channel. No row means the RETENTION_KEEP variable applies.
CREATE TABLE retention_settings (
  app         TEXT NOT NULL REFERENCES apps(id),
  channel     TEXT NOT NULL CHECK (channel IN ('dev', 'beta', 'release')),
  keep        INTEGER NOT NULL CHECK (keep >= 1),
  updated_at  INTEGER NOT NULL,
  PRIMARY KEY (app, channel)
);
