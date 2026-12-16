"""GITKITTIE-213: fast inventory, descriptor exhaustion, and serving on the tailnet."""
import asyncio
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import psutil
from aiohttp import web

import terminal_host
from process_tree import ProcessTable, TTLCache, tree_details
from report_codex_activity import process_details_many
from terminal_host import Tmux

class Clock:
    def __init__(self):
        self.now = 100.0

    def __call__(self):
        return self.now


class CacheTests(unittest.TestCase):
    def test_a_value_is_reused_until_it_expires_and_then_computed_again(self):
        clock, calls = Clock(), []
        cache = TTLCache(5, clock)
        compute = lambda: calls.append(1) or len(calls)
        self.assertEqual(cache.get("pane", compute), 1)
        clock.now += 4.9
        self.assertEqual(cache.get("pane", compute), 1)
        clock.now += 0.2
        self.assertEqual(cache.get("pane", compute), 2)

    def test_keys_do_not_share_values_and_clear_forgets_all(self):
        cache, calls = TTLCache(60, Clock()), []
        compute = lambda: calls.append(1) or len(calls)
        self.assertEqual((cache.get(("claude", 1), compute), cache.get(("claude", 2), compute)), (1, 2))
        cache.clear()
        self.assertEqual(cache.get(("claude", 1), compute), 3)

    def test_the_process_table_is_read_once_per_window_and_invalidation_forces_a_read(self):
        clock = Clock()
        table = ProcessTable(ttl=2, clock=clock, read=lambda: {10: 1, 11: 10, 12: 11, 13: 1})
        self.assertEqual(table.descendants(10), [10, 11, 12])
        self.assertEqual(table.descendants(1), [1, 10, 13, 11, 12])
        self.assertEqual(table.reads, 1)
        clock.now += 2.1
        table.descendants(10)
        self.assertEqual(table.reads, 2)
        table.invalidate()
        table.descendants(10)
        self.assertEqual(table.reads, 3)

    @unittest.skipUnless(sys.platform == "darwin" or sys.platform.startswith("linux"), "needs ps")
    def test_one_ps_describes_a_whole_process_tree(self):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])
        try:
            table = ProcessTable(ttl=0)
            details = tree_details(os.getpid(), table)
            self.assertIn(child.pid, details)
            self.assertEqual(details[child.pid].parent, os.getpid())
            ended = subprocess.Popen([sys.executable, "-c", "pass"])
            ended.wait()
            found = process_details_many([child.pid, ended.pid])
            self.assertEqual(found[child.pid].parent, os.getpid())
            self.assertNotIn(ended.pid, found, "a process that has gone is absent, not an error")
        finally:
            child.kill()
            child.wait()


class TmuxInventoryTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        if not shutil.which("tmux"):
            self.skipTest("tmux is needed")
        self.root = tempfile.mkdtemp(prefix="gkt-fast-")
        self.socket = str(Path(self.root) / "tmux")
        self.addCleanup(shutil.rmtree, self.root, True)
        self.addCleanup(lambda: subprocess.run(["tmux", "-S", self.socket, "kill-server"], capture_output=True))
        subprocess.run(["tmux", "-S", self.socket, "-f", "/dev/null", "new-session", "-d", "-s", "one"], check=True)

    async def test_requests_in_the_same_window_share_one_look_and_a_change_ends_it(self):
        tmux = Tmux("tmux", {"t": self.socket}, share_seconds=60)
        looks = []
        original = tmux.sessions

        async def counted(socket, **kwargs):
            looks.append(socket)
            return await original(socket, **kwargs)

        tmux.sessions = counted
        first, second = await asyncio.gather(tmux.inventory("t"), tmux.inventory("t"))
        self.assertEqual(len(looks), 1)
        self.assertIs(first, second)
        # tmux changed behind our back: shared until a command of ours changes things.
        subprocess.run(["tmux", "-S", self.socket, "new-session", "-d", "-s", "two"], check=True)
        self.assertEqual(len(await tmux.inventory("t")), 1)
        await tmux.run("t", "rename-session", "-t", "two", "three")
        self.assertEqual(len(await tmux.inventory("t")), 2)
        self.assertEqual(len(looks), 2)
        await tmux.run("t", "list-sessions")
        await tmux.inventory("t")
        self.assertEqual(len(looks), 2, "a read-only command must not end the sharing")

    async def test_a_failed_look_is_not_kept(self):
        tmux = Tmux("tmux", {"t": self.socket}, share_seconds=60)
        calls = []

        async def flaky(socket, **kwargs):
            calls.append(1)
            if len(calls) == 1:
                raise web.HTTPServiceUnavailable(text="tmux did not reply")
            return []

        tmux.sessions = flaky
        with self.assertRaises(web.HTTPServiceUnavailable):
            await tmux.inventory("t")
        await asyncio.sleep(0)
        self.assertEqual(await tmux.inventory("t"), [])

    async def test_a_window_of_zero_never_shares(self):
        tmux = Tmux("tmux", {"t": self.socket}, share_seconds=0)
        self.assertEqual(len(await tmux.inventory("t")), 1)
        subprocess.run(["tmux", "-S", self.socket, "new-session", "-d", "-s", "two"], check=True)
        self.assertEqual(len(await tmux.inventory("t")), 2)

    async def test_no_more_tmux_children_than_the_limit_run_at_once(self):
        tmux = Tmux("tmux", {"t": self.socket})
        running = peak = 0
        original = tmux.spawn

        async def watched(*args, **kwargs):
            nonlocal running, peak
            running += 1
            peak = max(peak, running)
            try:
                return await original(*args, **kwargs)
            finally:
                running -= 1

        tmux.spawn = watched
        await asyncio.gather(*(tmux.run("t", "list-sessions") for _ in range(40)))
        self.assertLessEqual(peak, terminal_host.TMUX_CHILDREN)
        self.assertGreater(peak, 1)


if __name__ == "__main__":
    unittest.main()
