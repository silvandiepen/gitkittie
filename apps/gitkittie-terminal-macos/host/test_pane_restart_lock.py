"""The restart lock between two hosts on one state folder (GITKITTIE-206)."""
import asyncio
import os
import tempfile
import threading
import time
import unittest
from pathlib import Path

from pane_restart import PaneRestarts


class RestartLockTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        os.chmod(self.root, 0o700)
        self.database = self.root / "restarts.sqlite3"

    def test_a_starting_host_waits_for_the_one_still_shutting_down(self):
        first = PaneRestarts(None, self.database)
        # The first host lets go of the lock after half a second, as one that awaits its restart jobs on the
        # way out and then exits.
        threading.Timer(0.5, os.close, (first.lock_fd,)).start()
        started = time.monotonic()
        second = PaneRestarts(None, self.database, lock_wait=5)
        self.assertGreaterEqual(time.monotonic() - started, 0.4)
        first.db.close()
        asyncio.run(second.close())

    def test_it_gives_up_with_a_clear_message_when_the_other_host_stays(self):
        first = PaneRestarts(None, self.database)
        try:
            with self.assertRaisesRegex(RuntimeError, "Another Terminal host is still running"):
                PaneRestarts(None, self.database, lock_wait=0.3)
        finally:
            asyncio.run(first.close())


if __name__ == "__main__":
    unittest.main()
