"""The "Needs you" inbox on the host: when each wait began, and which items a person has dealt with.

Two stores share the host's settings database.

`WaitSince` remembers when each session entered each state that can wait on a person (an agent state, an approval,
questions, a limit message) so an item has a start time that survives an inventory refresh and a host restart. A kind
that disappears for less than `GRACE` seconds is treated as continuing: hook reports expire after two minutes and the
screen sometimes cannot be read, which would otherwise make a long wait look new, and notify again.

`InboxState` is the done / later state, shared by every device paired with the host, one document with a revision like
the sidebar layout (`sidebar_layout.py`): a write from a stale revision is refused with the current document. An item is
keyed by the session's restore chain, the kind and the time the wait began, so a new wait after "done" is a new item.
"""
import json
import sqlite3
import time

from sidebar_layout import member_key

SEPARATOR = "\x1e"
GRACE = 90
PRUNE_AFTER = 30 * 24 * 3600
MAX_ITEMS = 5000
MAX_KEY = 600
STATES = {"done", "later"}


class Invalid(ValueError):
    pass


class Conflict(Exception):
    def __init__(self, current):
        super().__init__("The inbox changed on another device.")
        self.current = current


def wait_kinds(payload):
    """The kinds of waiting a session payload shows now: agent state, approval, questions, limit message."""
    kinds = []
    if payload.get("agent_state"):
        kinds.append("state:" + payload["agent_state"])
    if payload.get("pending_approval"):
        kinds.append("approval")
    if payload.get("pending_questions"):
        kinds.append("questions")
    if payload.get("limit_hit"):
        kinds.append("limit_hit")
    return kinds


def item_key(session_key, kind, since):
    return f"{session_key}{SEPARATOR}{kind}{SEPARATOR}{int(since)}"


class WaitSince:
    def __init__(self, db: sqlite3.Connection, clock=time.time):
        self.db = db
        self.clock = clock
        with db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS inbox_since (
                    session TEXT NOT NULL, kind TEXT NOT NULL, since INTEGER NOT NULL,
                    seen INTEGER NOT NULL, gone INTEGER,
                    PRIMARY KEY (session, kind)
                )
            """)

    def annotate(self, payloads, *, complete):
        """Adds `since` ({kind: epoch seconds}) to each session payload and keeps the store current.

        `complete` says every source answered, which is the only time unseen sessions may be forgotten."""
        now = int(self.clock())
        with self.db:
            for payload in payloads:
                session = member_key(payload)
                kinds = wait_kinds(payload)
                rows = {kind: (since, gone) for kind, since, gone in self.db.execute(
                    "SELECT kind, since, gone FROM inbox_since WHERE session = ?", (session,))}
                since = {}
                for kind in kinds:
                    if kind in rows:
                        began = rows[kind][0]
                        self.db.execute("UPDATE inbox_since SET seen = ?, gone = NULL WHERE session = ? AND kind = ?",
                                        (now, session, kind))
                    else:
                        began = now
                        self.db.execute("INSERT INTO inbox_since VALUES (?, ?, ?, ?, NULL)", (session, kind, now, now))
                    since[kind] = began
                for kind, (began, gone) in rows.items():
                    if kind in since:
                        continue
                    if gone is None:
                        self.db.execute("UPDATE inbox_since SET gone = ? WHERE session = ? AND kind = ?", (now, session, kind))
                        since[kind] = began
                    elif now - gone < GRACE:
                        since[kind] = began
                    else:
                        self.db.execute("DELETE FROM inbox_since WHERE session = ? AND kind = ?", (session, kind))
                if since:
                    payload["since"] = since
            if complete:
                self.db.execute("DELETE FROM inbox_since WHERE seen < ?", (now - PRUNE_AFTER,))


class InboxState:
    def __init__(self, db: sqlite3.Connection, clock=time.time):
        self.db = db
        self.clock = clock
        with db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS inbox_state (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    revision INTEGER NOT NULL, body TEXT NOT NULL
                )
            """)
            db.execute("CREATE TABLE IF NOT EXISTS inbox_seen (session TEXT PRIMARY KEY, seen INTEGER NOT NULL)")

    def read(self):
        row = self.db.execute("SELECT revision, body FROM inbox_state WHERE singleton = 1").fetchone()
        if row is None:
            return {"revision": 0, "items": {}}
        return {"revision": row[0], "items": json.loads(row[1])}

    @staticmethod
    def clean(items):
        """The validated items from a client's body; raises Invalid."""
        if not isinstance(items, dict) or len(items) > MAX_ITEMS:
            raise Invalid("Invalid inbox state.")
        kept = {}
        for key, entry in items.items():
            if not isinstance(key, str) or not 0 < len(key) <= MAX_KEY or key.count(SEPARATOR) != 2 \
                    or not isinstance(entry, dict) or entry.get("state") not in STATES:
                raise Invalid("Invalid inbox state.")
            until, at, by = entry.get("until"), entry.get("at"), entry.get("by")
            if entry["state"] == "later" and (type(until) is not int or until < 0):
                raise Invalid("A snoozed item needs the time it returns.")
            if type(at) is not int or at < 0 or (by is not None and (not isinstance(by, str) or len(by) > 80)):
                raise Invalid("Invalid inbox state.")
            kept[key] = {"state": entry["state"], "at": at,
                         **({"until": until} if entry["state"] == "later" else {}),
                         **({"by": by} if by else {})}
        return kept

    def write(self, base_revision, items):
        """Stores `items` when `base_revision` is current; else raises Conflict with the current document."""
        if isinstance(base_revision, bool) or not isinstance(base_revision, int):
            raise Invalid("Invalid inbox revision.")
        cleaned = self.clean(items)
        current = self.read()
        if base_revision != current["revision"]:
            raise Conflict(current)
        now = int(self.clock())
        with self.db:
            self.db.execute("""
                INSERT INTO inbox_state VALUES (1, ?, ?)
                ON CONFLICT(singleton) DO UPDATE SET revision=excluded.revision, body=excluded.body
            """, (current["revision"] + 1, json.dumps(cleaned)))
            sessions = {key.split(SEPARATOR)[0] for key in cleaned}
            self.db.executemany("INSERT OR IGNORE INTO inbox_seen VALUES (?, ?)", [(session, now) for session in sessions])
            self.db.execute("DELETE FROM inbox_seen WHERE session NOT IN (SELECT value FROM json_each(?))",
                            (json.dumps(sorted(sessions)),))
        return self.read()

    def observe(self, sessions):
        """Notes which remembered sessions the host lists now; forgets entries of sessions unseen for `PRUNE_AFTER`.

        Pass only a complete listing. Entries for things that are not sessions (a "recover:" key) have no listing to
        be seen in and age out by the time they were set."""
        now = int(self.clock())
        live = {member_key(session) for session in sessions}
        with self.db:
            self.db.executemany("UPDATE inbox_seen SET seen = ? WHERE session = ?", [(now, key) for key in live])
        current = self.read()
        stale = {session for (session,) in self.db.execute("SELECT session FROM inbox_seen WHERE seen < ?", (now - PRUNE_AFTER,))}
        stale |= {key.split(SEPARATOR)[0] for key, entry in current["items"].items()
                  if key.startswith("recover:") and entry["at"] < now - PRUNE_AFTER}
        doomed = [key for key in current["items"] if key.split(SEPARATOR)[0] in stale]
        if not doomed:
            return False
        items = {key: entry for key, entry in current["items"].items() if key not in doomed}
        with self.db:
            self.db.execute("UPDATE inbox_state SET revision = ?, body = ? WHERE singleton = 1",
                            (current["revision"] + 1, json.dumps(items)))
            self.db.executemany("DELETE FROM inbox_seen WHERE session = ?", [(session,) for session in stale])
        return True
