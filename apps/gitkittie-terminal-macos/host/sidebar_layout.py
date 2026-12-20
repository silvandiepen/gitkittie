"""The sidebar arrangement every device paired with this host shares: folders, their members, the order and favourites.

The layout is one document with a revision. A client reads it with the inventory and writes it back whole with the
revision it started from; a write from a stale revision is refused with the current layout so the client can apply its
change to that and retry. Collapsed state and which view a device shows are not part of it: they stay on each device.

Favourites came after the rest: a client that does not know them writes a layout without the key, and then the host keeps
the favourites it has rather than losing them.
"""
import json
import sqlite3
import time

MAX_FOLDERS = 200
MAX_MEMBERS = 5000
MAX_ORDER = 10000
MAX_NAME = 80
# A session the host has not listed for this long is forgotten (its folder membership and order slot). Folders stay.
PRUNE_AFTER = 30 * 24 * 3600


class Invalid(ValueError):
    pass


class Conflict(Exception):
    def __init__(self, current):
        super().__init__("The sidebar changed on another device.")
        self.current = current


def member_key(session):
    """What the layout remembers a session by: the first session of its restore chain, else its identity."""
    lineage = session.get("lineage")
    if lineage:
        return f"restore:{lineage}"
    return "session:" + "\x1f".join((session["socket"], session["id"], session["generation"]))


def order_key(token):
    return "order:" + "\x1f".join(token)


def session_token(session):
    return [session["socket"], session["id"], session["generation"]]


class SidebarLayout:
    def __init__(self, db: sqlite3.Connection, clock=time.time):
        self.db = db
        self.clock = clock
        with db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS sidebar_layout (
                    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                    revision INTEGER NOT NULL, body TEXT NOT NULL
                )
            """)
            db.execute("CREATE TABLE IF NOT EXISTS sidebar_seen (key TEXT PRIMARY KEY, seen INTEGER NOT NULL)")

    def read(self):
        row = self.db.execute("SELECT revision, body FROM sidebar_layout WHERE singleton = 1").fetchone()
        if row is None:
            return {"revision": 0, "folders": [], "membership": {}, "order": [], "favorites": []}
        return {"revision": row[0], "favorites": [], **json.loads(row[1])}

    @staticmethod
    def clean(body):
        """The validated layout from a client's body; raises Invalid. References to unknown folders are dropped."""
        if not isinstance(body, dict):
            raise Invalid("Invalid sidebar layout.")
        folders, membership, order = body.get("folders"), body.get("membership"), body.get("order")
        if not isinstance(folders, list) or not isinstance(membership, dict) or not isinstance(order, list) \
                or len(folders) > MAX_FOLDERS or len(membership) > MAX_MEMBERS or len(order) > MAX_ORDER:
            raise Invalid("Invalid sidebar layout.")
        kept, ids = [], set()
        for folder in folders:
            if not isinstance(folder, dict) or not isinstance(folder.get("id"), str) or not 1 <= len(folder["id"]) <= 64 \
                    or folder["id"] in ids:
                raise Invalid("Invalid sidebar folder.")
            name, color = folder.get("name"), folder.get("color")
            if not isinstance(name, str) or not name.isprintable() or not 1 <= len(name.strip()) <= MAX_NAME:
                raise Invalid("Enter a printable folder name of up to 80 characters.")
            if color is not None and (not isinstance(color, str) or not color.isalnum() or len(color) > 24):
                raise Invalid("Invalid folder colour.")
            ids.add(folder["id"])
            kept.append({"id": folder["id"], "name": name.strip(), "color": color})
        members = {}
        for key, folder in membership.items():
            if not isinstance(key, str) or not 0 < len(key) <= 512 or not isinstance(folder, str):
                raise Invalid("Invalid sidebar membership.")
            if folder in ids:
                members[key] = folder
        tokens, seen = [], set()
        for token in order:
            if not isinstance(token, list) or not 0 < len(token) <= 3 or not all(isinstance(part, str) and part for part in token):
                raise Invalid("Invalid sidebar order.")
            if token[0] == "folder" and (len(token) != 2 or token[1] not in ids):
                continue
            if tuple(token) not in seen:
                seen.add(tuple(token))
                tokens.append(token)
        cleaned = {"folders": kept, "membership": members, "order": tokens}
        if "favorites" in body:
            favorites = body["favorites"]
            if not isinstance(favorites, list) or len(favorites) > MAX_MEMBERS \
                    or not all(isinstance(key, str) and 0 < len(key) <= 512 for key in favorites):
                raise Invalid("Invalid sidebar favourites.")
            cleaned["favorites"] = list(dict.fromkeys(favorites))
        return cleaned

    def write(self, base_revision, body):
        """Stores `body` when `base_revision` is the current revision; else raises Conflict with the current layout."""
        if isinstance(base_revision, bool) or not isinstance(base_revision, int):
            raise Invalid("Invalid sidebar revision.")
        cleaned = self.clean(body)
        current = self.read()
        if base_revision != current["revision"]:
            raise Conflict(current)
        cleaned.setdefault("favorites", current["favorites"])
        now = int(self.clock())
        with self.db:
            self.db.execute("""
                INSERT INTO sidebar_layout VALUES (1, ?, ?)
                ON CONFLICT(singleton) DO UPDATE SET revision=excluded.revision, body=excluded.body
            """, (current["revision"] + 1, json.dumps(cleaned)))
            keys = set(cleaned["membership"]) | set(cleaned["favorites"]) \
                | {order_key(token) for token in cleaned["order"] if token[0] != "folder"}
            self.db.executemany("INSERT OR IGNORE INTO sidebar_seen VALUES (?, ?)", [(key, now) for key in keys])
            self.db.execute("DELETE FROM sidebar_seen WHERE key NOT IN (SELECT value FROM json_each(?))",
                            (json.dumps(sorted(keys)),))
        return self.read()

    def observe(self, sessions):
        """Notes which remembered sessions the host lists now and forgets those unseen for `PRUNE_AFTER`.

        Pass only a complete listing: with a source offline, its sessions are missing for no lasting reason.
        """
        now = int(self.clock())
        live = set()
        for session in sessions:
            live.add(member_key(session))
            live.add(order_key(session_token(session)))
        with self.db:
            self.db.executemany("UPDATE sidebar_seen SET seen = ? WHERE key = ?", [(now, key) for key in live])
        stale = {key for (key,) in self.db.execute("SELECT key FROM sidebar_seen WHERE seen < ?", (now - PRUNE_AFTER,))}
        if not stale:
            return False
        current = self.read()
        body = {"folders": current["folders"],
                "membership": {key: folder for key, folder in current["membership"].items() if key not in stale},
                "order": [token for token in current["order"] if token[0] == "folder" or order_key(token) not in stale],
                "favorites": [key for key in current["favorites"] if key not in stale]}
        with self.db:
            self.db.execute("UPDATE sidebar_layout SET revision = ?, body = ? WHERE singleton = 1",
                            (current["revision"] + 1, json.dumps(body)))
            self.db.executemany("DELETE FROM sidebar_seen WHERE key = ?", [(key,) for key in stale])
        return True
