"""Shared, short-lived looks at the process table for the inventory.

Every inventory refresh used to walk the whole process table once per agent pane and start one `ps` per process in
each pane's tree. With a dozen panes and a busy Mac that was most of the request. The table is now read once per
`TABLE_SECONDS` and shared, one `ps` answers for a whole pane tree, and the answers that only change when someone
starts or stops a program are kept for a few seconds per pane.
"""

import threading
import time

import psutil

from report_codex_activity import agent_on_terminal, process_details_many

TABLE_SECONDS = 2.0
ANSWER_SECONDS = 12.0


class TTLCache:
    """Computed values reused for `ttl` seconds per key. `clock` is injectable for tests."""

    def __init__(self, ttl, clock=time.monotonic, limit=512):
        self.ttl, self.clock, self.limit = ttl, clock, limit
        self.entries = {}
        self.lock = threading.Lock()

    def get(self, key, compute):
        now = self.clock()
        with self.lock:
            entry = self.entries.get(key)
            if entry and now - entry[0] < self.ttl:
                return entry[1]
        value = compute()
        with self.lock:
            self.entries[key] = (now, value)
            if len(self.entries) > self.limit:
                for stale in [k for k, (at, _) in self.entries.items() if now - at >= self.ttl]:
                    del self.entries[stale]
        return value

    def clear(self):
        with self.lock:
            self.entries.clear()


class ProcessTable:
    """parent -> children of every process, read at most once per `ttl` seconds."""

    def __init__(self, ttl=TABLE_SECONDS, clock=time.monotonic, read=None):
        self.ttl, self.clock = ttl, clock
        self.read = read or (lambda: {p.pid: p.info["ppid"] for p in psutil.process_iter(["ppid"])})
        self.taken = None
        self.children = {}
        self.lock = threading.Lock()
        self.reads = 0

    def descendants(self, pid):
        """`pid` and everything it started, in breadth-first order."""
        with self.lock:
            now = self.clock()
            if self.taken is None or now - self.taken >= self.ttl:
                children = {}
                for child, parent in self.read().items():
                    children.setdefault(parent, []).append(child)
                self.children, self.taken = children, now
                self.reads += 1
            children = self.children
        found, queue = [pid], [pid]
        while queue:
            for child in children.get(queue.pop(0), ()):
                if child not in found:
                    found.append(child)
                    queue.append(child)
        return found

    def invalidate(self):
        with self.lock:
            self.taken = None


TABLE = ProcessTable()
ANSWERS = TTLCache(ANSWER_SECONDS)


def tree_details(pane_pid, table=None):
    """{pid: ProcessDetails} for the pane's process and its descendants, from one `ps`."""
    return process_details_many((table or TABLE).descendants(pane_pid))
