"""GITKITTIE-213: the host database keeps writing when the process is out of file descriptors."""
import os
import resource
import shutil
import sqlite3
import tempfile
import unittest
from pathlib import Path

import terminal_host
from pane_restart import PaneRestarts
from terminal_host import Tmux


class DescriptorExhaustionTests(unittest.TestCase):
    """The inventory's database writes failed with "unable to open database file" when the host ran out of descriptors:
    SQLite creates a rollback journal for every write in the default mode."""

    def exhaust(self):
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        resource.setrlimit(resource.RLIMIT_NOFILE, (min(soft, 256), hard))
        held = []
        self.addCleanup(lambda: [os.close(fd) for fd in held])
        self.addCleanup(resource.setrlimit, resource.RLIMIT_NOFILE, (soft, hard))
        try:
            while True:
                held.append(os.open(os.devnull, os.O_RDONLY))
        except OSError:
            pass

    def test_the_host_database_still_writes_with_no_descriptor_to_spare(self):
        root = Path(tempfile.mkdtemp(prefix="gkt-wal-"))
        self.addCleanup(shutil.rmtree, root, True)
        restarts = PaneRestarts(Tmux("tmux", {}), root / "restarts.sqlite3")
        self.addCleanup(restarts.db.close)
        with restarts.db:
            restarts.db.execute("CREATE TABLE t (a)")
        self.assertEqual(restarts.db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
        self.exhaust()
        with restarts.db:
            restarts.db.execute("INSERT INTO t VALUES (1)")
        self.assertEqual(restarts.db.execute("SELECT COUNT(*) FROM t").fetchone()[0], 1)

    def test_the_default_journal_mode_fails_the_same_way(self):
        root = Path(tempfile.mkdtemp(prefix="gkt-delete-"))
        self.addCleanup(shutil.rmtree, root, True)
        db = sqlite3.connect(root / "plain.sqlite3")
        self.addCleanup(db.close)
        with db:
            db.execute("CREATE TABLE t (a)")
        self.exhaust()
        with self.assertRaisesRegex(sqlite3.OperationalError, "unable to open database file"):
            with db:
                db.execute("INSERT INTO t VALUES (1)")

    def test_the_descriptor_limit_is_raised_toward_the_hard_limit(self):
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        self.addCleanup(resource.setrlimit, resource.RLIMIT_NOFILE, (soft, hard))
        resource.setrlimit(resource.RLIMIT_NOFILE, (256, hard))
        raised = terminal_host.raise_descriptor_limit()
        self.assertGreater(raised, 256) if hard > 256 else self.assertEqual(raised, 256)


if __name__ == "__main__":
    unittest.main()
