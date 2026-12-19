"""Timestamped usage samples per account and window, kept for the current reset window only, and the estimate
of when a window runs out at the recent pace.

Samples live in a small SQLite file in the host's state folder. A sample is a percentage and a time, never a token or
an account identifier: the account is named by its agent and folder. When a window resets, the samples of the window
before it are removed, so nothing older than the current window (and a day of grace) stays.
"""
from __future__ import annotations

import os
import sqlite3
from contextlib import closing

KEEP_AFTER_RESET = 86400
# A forecast needs a dense, fresh and steady series; otherwise there is no forecast at all.
MIN_SAMPLES = 4
MIN_SPAN = 20 * 60
RECENT_SECONDS = 2 * 3600
MAX_AGE = 15 * 60
MIN_FIT = 0.85
# Readings may jitter a little (whole percentages); a drop larger than this is a different window or a bad reading.
MAX_DROP = 1.0


class UsageHistory:
    def __init__(self, path):
        self.path = str(path)
        fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
        os.close(fd)
        with closing(self.connect()) as db, db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS usage_samples (
                    account TEXT NOT NULL, window TEXT NOT NULL, at INTEGER NOT NULL,
                    used REAL NOT NULL, resets_at INTEGER NOT NULL,
                    PRIMARY KEY (account, window, at)
                )
            """)

    def connect(self):
        return sqlite3.connect(self.path, timeout=2)

    def record(self, account, window, at, used, resets_at, now):
        """Store one reading. Samples of an earlier reset window of the same limit are dropped, and so is anything
        that ended more than a day ago. A reading that belongs to an earlier window than the stored ones is ignored."""
        with closing(self.connect()) as db, db:
            newest = db.execute("SELECT MAX(resets_at) FROM usage_samples WHERE account = ? AND window = ?",
                                (account, window)).fetchone()[0]
            if newest is not None and resets_at < newest:
                return
            db.execute("INSERT OR IGNORE INTO usage_samples(account, window, at, used, resets_at) VALUES (?, ?, ?, ?, ?)",
                       (account, window, int(at), float(used), int(resets_at)))
            db.execute("DELETE FROM usage_samples WHERE account = ? AND window = ? AND resets_at < ?",
                       (account, window, int(resets_at)))
            db.execute("DELETE FROM usage_samples WHERE resets_at < ?", (int(now) - KEEP_AFTER_RESET,))

    def samples(self, account, window, resets_at):
        """[(time, used)] of the window that ends at `resets_at`, oldest first."""
        with closing(self.connect()) as db:
            rows = db.execute("SELECT at, used FROM usage_samples WHERE account = ? AND window = ? AND resets_at = ? "
                              "ORDER BY at", (account, window, int(resets_at))).fetchall()
        return [(at, used) for at, used in rows]


def exhaustion(samples, now, resets_at):
    """When the window runs out at the recent pace, as a time, or None.

    None unless the readings are dense (at least MIN_SAMPLES over MIN_SPAN), fresh (the newest within MAX_AGE),
    rising and steady (a straight line fits them), and the pace would use the window up before it resets.
    """
    recent = [(at, used) for at, used in samples if at >= now - RECENT_SECONDS]
    if len(recent) < MIN_SAMPLES or recent[-1][0] - recent[0][0] < MIN_SPAN or now - recent[-1][0] > MAX_AGE:
        return None
    if any(later[1] < earlier[1] - MAX_DROP for earlier, later in zip(recent, recent[1:])):
        return None
    count = len(recent)
    mean_time = sum(at for at, _ in recent) / count
    mean_used = sum(used for _, used in recent) / count
    spread = sum((at - mean_time) ** 2 for at, _ in recent)
    total = sum((used - mean_used) ** 2 for _, used in recent)
    if spread == 0 or total == 0:
        return None
    covariance = sum((at - mean_time) * (used - mean_used) for at, used in recent)
    slope = covariance / spread
    if slope <= 0 or covariance ** 2 / (spread * total) < MIN_FIT:
        return None
    last_at, last_used = recent[-1]
    runs_out = last_at + (100 - last_used) / slope
    if runs_out <= now or runs_out >= resets_at:
        return None
    return int(runs_out)
