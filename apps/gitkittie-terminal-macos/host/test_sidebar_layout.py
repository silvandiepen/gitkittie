import sqlite3
import unittest

from sidebar_layout import PRUNE_AFTER, Conflict, Invalid, SidebarLayout, member_key, order_key, session_token


def layout(folders=(), membership=None, order=()):
    return {"folders": list(folders), "membership": membership or {}, "order": list(order)}


def session(identity, lineage=None):
    return {"socket": "test", "id": identity, "generation": "1.2.3", **({"lineage": lineage} if lineage else {})}


class SidebarLayoutTests(unittest.TestCase):
    def setUp(self):
        self.now = 1_000_000
        self.layout = SidebarLayout(sqlite3.connect(":memory:"), clock=lambda: self.now)

    def test_starts_empty_and_every_write_advances_the_revision(self):
        self.assertEqual(self.layout.read(), {"revision": 0, "folders": [], "membership": {}, "order": [], "favorites": []})
        folder = {"id": "f1", "name": "Work", "color": "blue"}
        stored = self.layout.write(0, layout([folder], {"restore:abc": "f1"}, [["folder", "f1"]]))
        self.assertEqual(stored["revision"], 1)
        self.assertEqual(stored["folders"], [folder])
        self.assertEqual(self.layout.write(1, layout([folder]))["revision"], 2)

    def test_a_write_from_a_stale_revision_is_refused_with_the_current_layout(self):
        folder = {"id": "f1", "name": "Work", "color": None}
        self.layout.write(0, layout([folder]))
        with self.assertRaises(Conflict) as raised:
            self.layout.write(0, layout())
        self.assertEqual(raised.exception.current["folders"], [folder])
        self.assertEqual(self.layout.read()["revision"], 1)

    def test_it_survives_reopening_the_database(self):
        db = sqlite3.connect(":memory:")
        SidebarLayout(db).write(0, layout([{"id": "f1", "name": "Work", "color": None}]))
        self.assertEqual(SidebarLayout(db).read()["folders"][0]["name"], "Work")

    def test_validation(self):
        for bad in (None, {}, layout([{"id": "f", "name": ""}]), layout([{"id": "f", "name": "x\n"}]),
                    layout([{"id": "f", "name": "a"}, {"id": "f", "name": "b"}]),
                    layout([{"id": "f", "name": "a", "color": 3}]), layout(order=[["a", "b", "c", "d"]]),
                    layout(membership={"k": 1})):
            with self.assertRaises(Invalid, msg=bad):
                self.layout.write(0, bad)
        with self.assertRaises(Invalid):
            self.layout.write("0", layout())
        self.assertEqual(self.layout.read()["revision"], 0)

    def test_references_to_unknown_folders_are_dropped(self):
        stored = self.layout.write(0, layout([{"id": "f1", "name": "Work"}], {"a": "f1", "b": "gone"},
                                             [["folder", "gone"], ["folder", "f1"], ["folder", "f1"], ["t", "1", "2"]]))
        self.assertEqual(stored["membership"], {"a": "f1"})
        self.assertEqual(stored["order"], [["folder", "f1"], ["t", "1", "2"]])

    def test_sessions_unseen_for_a_long_time_are_forgotten_but_folders_stay(self):
        gone, kept = session("gone"), session("kept")
        folder = {"id": "f1", "name": "Work", "color": None}
        self.layout.write(0, layout([folder], {member_key(gone): "f1", member_key(kept): "f1"},
                                    [["folder", "f1"], session_token(gone), session_token(kept)]))
        self.now += PRUNE_AFTER - 10
        self.assertFalse(self.layout.observe([kept]))
        self.now += 20
        revision = self.layout.read()["revision"]
        self.assertTrue(self.layout.observe([kept]))
        stored = self.layout.read()
        self.assertEqual(stored["membership"], {member_key(kept): "f1"})
        self.assertEqual(stored["order"], [["folder", "f1"], session_token(kept)])
        self.assertEqual(stored["folders"], [folder])
        self.assertEqual(stored["revision"], revision + 1)

    def test_a_listed_session_keeps_its_place_and_a_restored_one_shares_its_lineage_key(self):
        first, restored = session("one", "chain"), session("two", "chain")
        self.assertEqual(member_key(first), member_key(restored))
        self.layout.write(0, layout([{"id": "f1", "name": "Work"}], {member_key(first): "f1"}))
        self.now += PRUNE_AFTER * 3
        self.assertFalse(self.layout.observe([restored]))
        self.assertEqual(self.layout.read()["membership"], {member_key(first): "f1"})
        self.assertTrue(order_key(["a", "b", "c"]).startswith("order:"))

    def test_favourites_are_shared_and_an_older_client_keeps_them(self):
        one, two = session("one"), session("two", "chain")
        stored = self.layout.write(0, {**layout(), "favorites": [member_key(one), member_key(two), member_key(one)]})
        self.assertEqual(stored["favorites"], [member_key(one), member_key(two)])
        # A client from before favourites writes folders only: the favourites stay.
        stored = self.layout.write(1, layout([{"id": "f1", "name": "Work"}]))
        self.assertEqual(stored["favorites"], [member_key(one), member_key(two)])
        self.assertEqual(self.layout.write(2, {**layout(), "favorites": []})["favorites"], [])
        for bad in ("x", [3], [""], ["k" * 513]):
            with self.assertRaises(Invalid, msg=bad):
                self.layout.write(3, {**layout(), "favorites": bad})

    def test_a_favourite_unseen_for_a_long_time_is_forgotten(self):
        gone, kept = session("gone"), session("kept")
        self.layout.write(0, {**layout(), "favorites": [member_key(gone), member_key(kept)]})
        self.now += PRUNE_AFTER + 10
        self.assertTrue(self.layout.observe([kept]))
        self.assertEqual(self.layout.read()["favorites"], [member_key(kept)])
