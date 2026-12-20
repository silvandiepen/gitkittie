"""Git for sessions: worktrees, the change list, diffs, commit, push credentials and removal. Local repositories only."""

import asyncio
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import session_git
from terminal_host import Device, Host, Tmux, create_app


def sh(folder, *arguments):
    return subprocess.check_output(["git", "-C", str(folder), *arguments], text=True,
                                   stderr=subprocess.STDOUT).strip()


class GitFixture(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="gkg-")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name).resolve()
        config = self.root / "gitconfig"
        config.write_text("[user]\n\tname = Test\n\temail = test@example.test\n[init]\n\tdefaultBranch = main\n"
                          "[commit]\n\tgpgsign = false\n")
        environment = patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": str(config), "GIT_CONFIG_NOSYSTEM": "1"})
        environment.start()
        self.addCleanup(environment.stop)
        self.repo = self.root / "My Repo"
        self.repo.mkdir()
        sh(self.repo, "init", "-q")
        (self.repo / "a.txt").write_text("one\ntwo\nthree\n")
        (self.repo / "b.txt").write_text("keep\n")
        sh(self.repo, "add", "-A")
        sh(self.repo, "commit", "-q", "-m", "Initial")
        self.worktrees = self.root / "wt"


class WorktreeTests(GitFixture):
    def test_plan_describes_the_base_and_the_path(self):
        plan = session_git.plan_worktree(self.repo, "claude/fix-login", self.worktrees)
        self.assertTrue(plan["repo"])
        self.assertIsNone(plan["error"])
        self.assertEqual((plan["base_branch"], plan["base"]), ("main", sh(self.repo, "rev-parse", "HEAD")))
        self.assertEqual(plan["path"], str(self.worktrees / "My-Repo" / "claude-fix-login"))

    def test_default_location_is_under_repositories_worktrees(self):
        self.assertEqual(session_git.effective_root("", "/home/x"), Path("/home/x/Repositories/_worktrees"))
        self.assertEqual(session_git.effective_root("~/wt", "/home/x"), Path.home() / "wt")

    def test_plan_refuses_a_folder_outside_git_and_an_unborn_repository(self):
        plain = self.root / "plain"
        plain.mkdir()
        plan = session_git.plan_worktree(plain, "x", self.worktrees)
        self.assertFalse(plan["repo"])
        self.assertIn("not inside a git repository", plan["error"])
        empty = self.root / "empty"
        empty.mkdir()
        sh(empty, "init", "-q")
        self.assertIn("no commits", session_git.plan_worktree(empty, "x", self.worktrees)["error"])

    def test_plan_validates_names_and_existing_branches(self):
        for name in ("", "-x", "a..b", "a//b", "a b", "x.lock", "x/", "a@{b", "x~1", "x^"):
            with self.subTest(name):
                self.assertIsNotNone(session_git.plan_worktree(self.repo, name, self.worktrees)["error"]
                                     if name else session_git.check_branch(name))
        sh(self.repo, "branch", "taken")
        self.assertIn("already exists", session_git.plan_worktree(self.repo, "taken", self.worktrees)["error"])

    def test_add_creates_a_branch_from_the_base_in_a_new_folder(self):
        sh(self.repo, "switch", "-q", "-c", "feature")
        (self.repo / "c.txt").write_text("c\n")
        sh(self.repo, "add", "-A")
        sh(self.repo, "commit", "-q", "-m", "On feature")
        plan = session_git.plan_worktree(self.repo, "claude/try", self.worktrees)
        self.assertEqual(plan["base_branch"], "feature")
        path = session_git.add_worktree(plan)
        self.assertEqual(sh(path, "branch", "--show-current"), "claude/try")
        self.assertEqual(sh(path, "rev-parse", "HEAD"), sh(self.repo, "rev-parse", "HEAD"))
        self.assertTrue((path / "c.txt").exists())
        # A second try collides with the folder and the branch.
        self.assertIsNotNone(session_git.plan_worktree(self.repo, "claude/try", self.worktrees)["error"])
        with self.assertRaises(web.HTTPConflict):
            session_git.add_worktree(plan)
        linked = session_git.repo_of(path)
        self.assertTrue(linked.linked)
        self.assertEqual(linked.name, "My Repo")
        self.assertEqual(session_git.quick_branch(path), ("claude/try", True))
        self.assertIsNone(session_git.quick_branch(self.root))
        self.assertEqual(session_git.quick_branch(self.repo), ("feature", False))

    def test_a_dirty_main_checkout_does_not_matter(self):
        (self.repo / "a.txt").write_text("changed\n")
        plan = session_git.plan_worktree(self.repo, "side", self.worktrees)
        path = session_git.add_worktree(plan)
        self.assertEqual((path / "a.txt").read_text(), "one\ntwo\nthree\n")

    def test_worktree_location_setting_is_validated(self):
        self.assertEqual(session_git.check_root("", self.root), "")
        self.assertEqual(session_git.check_root(None, self.root), "")
        self.assertEqual(session_git.check_root(str(self.worktrees), self.root), str(self.worktrees))
        for bad in ("relative/path", "/", str(self.root), 5, "x\x00y"):
            with self.subTest(bad), self.assertRaises(web.HTTPBadRequest):
                session_git.check_root(bad, self.root)
        blocker = self.root / "file"
        blocker.write_text("x")
        with self.assertRaises(web.HTTPBadRequest):
            session_git.check_root(str(blocker / "below"), self.root)

    def test_remove_keeps_the_branch_unless_asked(self):
        plan = session_git.plan_worktree(self.repo, "gone", self.worktrees)
        path = session_git.add_worktree(plan)
        base = sh(self.repo, "rev-parse", "HEAD")
        self.assertEqual(session_git.removal_check(path, base), {"dirty": 0, "unpushed": 0})
        result = session_git.remove_worktree(self.repo, path, "gone", force=False, delete_branch=False)
        self.assertEqual(result, {"branch_kept": True})
        self.assertFalse(path.exists())
        self.assertIn("gone", sh(self.repo, "branch", "--list", "gone"))
        path = session_git.add_worktree(session_git.plan_worktree(self.repo, "gone2", self.worktrees))
        self.assertEqual(session_git.remove_worktree(self.repo, path, "gone2", force=False, delete_branch=True),
                         {"branch_kept": False})
        self.assertEqual(sh(self.repo, "branch", "--list", "gone2"), "")

    def test_remove_refuses_dirty_worktrees_without_force(self):
        path = session_git.add_worktree(session_git.plan_worktree(self.repo, "dirty", self.worktrees))
        (path / "new.txt").write_text("x\n")
        self.assertEqual(session_git.removal_check(path)["dirty"], 1)
        with self.assertRaises(web.HTTPConflict):
            session_git.remove_worktree(self.repo, path, "dirty", force=False, delete_branch=False)
        self.assertTrue(path.exists())
        session_git.remove_worktree(self.repo, path, "dirty", force=True, delete_branch=False)
        self.assertFalse(path.exists())

    def test_commits_not_on_a_remote_count_as_unpushed(self):
        path = session_git.add_worktree(session_git.plan_worktree(self.repo, "work", self.worktrees))
        (path / "n.txt").write_text("n\n")
        session_git.commit_all(path, "Add n")
        self.assertEqual(session_git.removal_check(path, sh(self.repo, "rev-parse", "main"))["unpushed"], 1)


class ChangeTests(GitFixture):
    def test_lists_staged_unstaged_and_untracked_with_counts(self):
        (self.repo / "a.txt").write_text("one\nTWO\nthree\nfour\n")
        sh(self.repo, "add", "a.txt")
        (self.repo / "a.txt").write_text("one\nTWO\nthree\nfour\nfive\n")
        (self.repo / "b.txt").unlink()
        (self.repo / "new.txt").write_text("x\ny\n")
        (self.repo / "dir").mkdir()
        (self.repo / "dir" / "deep.bin").write_bytes(b"\x00\x01\x02")
        files, truncated = session_git.changes(self.repo)
        self.assertFalse(truncated)
        by = {(item["path"], item["area"]): item for item in files}
        self.assertEqual((by["a.txt", "staged"]["additions"], by["a.txt", "staged"]["deletions"]), (2, 1))
        self.assertEqual((by["a.txt", "unstaged"]["additions"], by["a.txt", "unstaged"]["deletions"]), (1, 0))
        self.assertEqual(by["b.txt", "unstaged"]["status"], "deleted")
        self.assertEqual(by["b.txt", "unstaged"]["deletions"], 1)
        self.assertEqual(by["new.txt", "untracked"]["additions"], 2)
        self.assertTrue(by["dir/deep.bin", "untracked"]["binary"])
        self.assertEqual([item["area"] for item in files], sorted((item["area"] for item in files),
                                                                  key=["staged", "unstaged", "untracked"].index))

    def test_binary_tracked_files_are_marked(self):
        (self.repo / "img.bin").write_bytes(b"\x00\x01")
        sh(self.repo, "add", "-A")
        sh(self.repo, "commit", "-q", "-m", "binary")
        (self.repo / "img.bin").write_bytes(b"\x00\x02\x03")
        files, _ = session_git.changes(self.repo)
        self.assertTrue(files[0]["binary"])
        self.assertEqual(session_git.file_diff(self.repo, "img.bin", "unstaged"),
                         {"path": "img.bin", "area": "unstaged", "binary": True, "hunks": [], "truncated": False})

    def test_diff_has_numbered_lines(self):
        (self.repo / "a.txt").write_text("one\nTWO\nthree\nfour\n")
        diff = session_git.file_diff(self.repo, "a.txt", "unstaged")
        lines = diff["hunks"][0]["lines"]
        self.assertEqual([(line["kind"], line["old"], line["new"], line["text"]) for line in lines], [
            ("context", 1, 1, "one"), ("del", 2, None, "two"), ("add", None, 2, "TWO"),
            ("context", 3, 3, "three"), ("add", None, 4, "four")])
        self.assertTrue(diff["hunks"][0]["header"].startswith("@@ -1,3 +1,4 @@"))

    def test_staged_and_untracked_diffs(self):
        (self.repo / "a.txt").write_text("changed\n")
        sh(self.repo, "add", "a.txt")
        with self.assertRaises(web.HTTPConflict):
            session_git.file_diff(self.repo, "a.txt", "unstaged")
        staged = session_git.file_diff(self.repo, "a.txt", "staged")
        self.assertEqual([line["kind"] for line in staged["hunks"][0]["lines"]], ["del", "del", "del", "add"])
        (self.repo / "u.txt").write_text("first\nsecond\n")
        untracked = session_git.file_diff(self.repo, "u.txt", "untracked")
        self.assertEqual([(line["kind"], line["new"], line["text"]) for line in untracked["hunks"][0]["lines"]],
                         [("add", 1, "first"), ("add", 2, "second")])

    def test_diff_is_limited_in_size(self):
        (self.repo / "big.txt").write_text("".join(f"line {number}\n" for number in range(session_git.MAX_DIFF_LINES + 50)))
        diff = session_git.file_diff(self.repo, "big.txt", "untracked")
        self.assertTrue(diff["truncated"])
        self.assertEqual(len(diff["hunks"][0]["lines"]), session_git.MAX_DIFF_LINES)
        sh(self.repo, "add", "big.txt")
        staged = session_git.file_diff(self.repo, "big.txt", "staged")
        self.assertTrue(staged["truncated"])

    def test_diff_only_serves_files_in_the_change_list(self):
        outside = self.root / "secret.txt"
        outside.write_text("secret\n")
        for name in ("../secret.txt", str(outside), "b.txt", "missing.txt"):
            with self.subTest(name), self.assertRaises(web.HTTPConflict):
                session_git.file_diff(self.repo, name, "untracked")
        (self.repo / "link").symlink_to(outside)
        with self.assertRaises(web.HTTPConflict):
            session_git.file_diff(self.repo, "link", "untracked")

    def test_a_long_change_list_is_cut(self):
        for number in range(session_git.MAX_FILES + 3):
            (self.repo / f"f{number:04}.txt").write_text("x\n")
        files, truncated = session_git.changes(self.repo)
        self.assertTrue(truncated)
        self.assertEqual(len(files), session_git.MAX_FILES)


class CommitTests(GitFixture):
    def test_commit_stages_everything_and_returns_the_hash(self):
        (self.repo / "a.txt").write_text("changed\n")
        (self.repo / "new.txt").write_text("new\n")
        (self.repo / "b.txt").unlink()
        sha = session_git.commit_all(self.repo, "  Do things  ")
        self.assertEqual(sh(self.repo, "log", "-1", "--format=%s"), "Do things")
        self.assertEqual(sha, sh(self.repo, "rev-parse", "--short", "HEAD"))
        self.assertEqual(sh(self.repo, "status", "--porcelain"), "")

    def test_commit_refuses_an_empty_message_and_nothing_to_commit(self):
        (self.repo / "a.txt").write_text("changed\n")
        for message in ("", "   ", None, "x" * (session_git.MAX_MESSAGE + 1)):
            with self.subTest(message), self.assertRaises(web.HTTPBadRequest):
                session_git.commit_all(self.repo, message)
        session_git.commit_all(self.repo, "First")
        with self.assertRaises(web.HTTPConflict) as caught:
            session_git.commit_all(self.repo, "Again")
        self.assertIn("nothing to commit", caught.exception.text)

    def test_hooks_run_and_their_refusal_is_reported(self):
        hook = self.repo / ".git" / "hooks" / "pre-commit"
        hook.write_text("#!/bin/sh\necho 'lint failed: no tabs' >&2\nexit 1\n")
        hook.chmod(0o755)
        (self.repo / "a.txt").write_text("changed\n")
        with self.assertRaises(web.HTTPConflict) as caught:
            session_git.commit_all(self.repo, "Blocked")
        self.assertIn("lint failed: no tabs", caught.exception.text)
        self.assertEqual(sh(self.repo, "log", "-1", "--format=%s"), "Initial")
        hook.write_text("#!/bin/sh\ntouch \"$(git rev-parse --absolute-git-dir)/hook-ran\"\n")
        session_git.commit_all(self.repo, "Allowed")
        self.assertTrue((self.repo / ".git" / "hook-ran").exists())

    def test_summary_lists_commits_not_on_the_base(self):
        path = session_git.add_worktree(session_git.plan_worktree(self.repo, "claude/topic", self.worktrees))
        (path / "t.txt").write_text("t\n")
        session_git.commit_all(path, "Add topic file")
        (path / "u.txt").write_text("u\n")
        recorded = {"base_branch": "main", "base": sh(self.repo, "rev-parse", "main")}
        summary = session_git.summary(path, recorded)
        self.assertEqual((summary["branch"], summary["base"], summary["repo"]), ("claude/topic", "main", "My Repo"))
        self.assertEqual([item["subject"] for item in summary["commits"]], ["Add topic file"])
        self.assertEqual([item["path"] for item in summary["files"]], ["u.txt"])
        self.assertEqual(summary["unpushed"], 1)
        self.assertIsNone(summary["remote"])
        self.assertEqual(summary["draft"]["title"], "Add topic file")

    def test_summary_outside_a_repository_is_a_conflict(self):
        with self.assertRaises(web.HTTPConflict):
            session_git.summary(self.root, None)


class PushTests(GitFixture):
    def setUp(self):
        super().setUp()
        self.bare = self.root / "remote.git"
        sh(self.root, "init", "-q", "--bare", str(self.bare))
        self.context = {"arguments_prefix": ["-c", "credential.helper=!f() { echo username=u; echo password=SECRET; }; f"],
                        "environment": {"GITPONT_USERNAME": "u", "GITPONT_TOKEN": "SECRET", "GIT_TERMINAL_PROMPT": "0"}}

    def test_remote_addresses_get_an_https_form(self):
        cases = {
            "git@github.com:owner/name.git": ("https://github.com/owner/name.git", "github.com", "git@github.com:"),
            "ssh://git@gitlab.com/owner/name.git": ("https://gitlab.com/owner/name.git", "gitlab.com", "ssh://git@gitlab.com/"),
            "https://codeberg.org/owner/name": ("https://codeberg.org/owner/name", "codeberg.org", None),
        }
        for address, (https, host, rewrite) in cases.items():
            with self.subTest(address):
                self.assertEqual(session_git.https_form(address), {"https_url": https, "host": host, "rewrite": rewrite})
        self.assertIsNone(session_git.https_form("https://user:token@github.com/o/n.git")["https_url"])
        self.assertIsNone(session_git.https_form("/local/path.git")["https_url"])

    def test_credentials_must_have_gitponts_shape(self):
        self.assertEqual(session_git.check_credentials(self.context)[0][0], "-c")
        bad = [None, {}, {**self.context, "arguments_prefix": ["-c", "core.sshCommand=evil"]},
               {**self.context, "arguments_prefix": ["-c", "credential.helper=x", "-c", "core.pager=evil"]},
               {**self.context, "environment": {**self.context["environment"], "GIT_SSH_COMMAND": "evil"}},
               {**self.context, "environment": {"GITPONT_USERNAME": "u"}}]
        for context in bad:
            with self.subTest(context), self.assertRaises(web.HTTPBadRequest):
                session_git.check_credentials(context)

    def test_push_refuses_without_a_remote_or_over_a_local_path(self):
        with self.assertRaises(web.HTTPConflict) as caught:
            session_git.push(self.repo, self.context)
        self.assertIn("no remote", caught.exception.text)
        sh(self.repo, "remote", "add", "origin", str(self.bare))
        with self.assertRaises(web.HTTPConflict) as caught:
            session_git.push(self.repo, self.context)
        self.assertIn("https", caught.exception.text)

    def test_push_runs_git_with_only_gitponts_credentials(self):
        sh(self.repo, "remote", "add", "origin", "git@github.example:owner/name.git")
        seen = {}

        def fake(folder, *arguments, **options):
            seen.update(arguments=arguments, options=options)
            return 1, b"", "remote: SECRET leaked? fatal: could not push"
        with patch("session_git.run", side_effect=lambda f, *a, **o: fake(f, *a, **o) if a[0] == "push"
                   else session_git_run(f, *a, **o)) as _:
            with self.assertRaises(web.HTTPConflict) as caught:
                session_git.push(self.repo, self.context)
        self.assertNotIn("SECRET", caught.exception.text)
        self.assertEqual(seen["arguments"], ("push", "--set-upstream", "origin", "refs/heads/main:refs/heads/main"))
        prefix = seen["options"]["prefix"]
        self.assertEqual(prefix[:3], ["-c", "credential.helper=", "-c"])
        self.assertIn("url.https://github.example/.insteadOf=git@github.example:", prefix)
        self.assertEqual(seen["options"]["extra"]["GITPONT_TOKEN"], "SECRET")


class RemoteBaseTests(GitFixture):
    """A worktree starts from the remote's latest default branch: a bare origin and a clone, real git throughout."""

    def setUp(self):
        super().setUp()
        self.origin = self.root / "origin.git"
        sh(self.root, "init", "-q", "--bare", str(self.origin))
        sh(self.repo, "remote", "add", "origin", str(self.origin))
        sh(self.repo, "push", "-q", "-u", "origin", "main")
        sh(self.origin, "symbolic-ref", "HEAD", "refs/heads/main")
        sh(self.repo, "remote", "set-head", "origin", "main")
        # A second clone moves origin/main ahead of this checkout.
        self.other = self.root / "other"
        sh(self.root, "clone", "-q", str(self.origin), str(self.other))
        (self.other / "new.txt").write_text("new\n")
        sh(self.other, "add", "-A")
        sh(self.other, "commit", "-q", "-m", "Newer on origin")
        sh(self.other, "push", "-q", "origin", "main")

    def test_default_base_is_origins_default_branch_fetched_when_the_worktree_is_added(self):
        sh(self.repo, "switch", "-q", "-c", "feature")
        plan = session_git.plan_worktree(self.repo, "feat/fresh", self.worktrees)
        self.assertEqual((plan["base_label"], plan["base_branch"], plan["error"]), ("origin/main", "main", None))
        stale = plan["base"]
        path = session_git.add_worktree(plan)
        latest = sh(self.other, "rev-parse", "HEAD")
        self.assertNotEqual(stale, latest)
        self.assertEqual((plan["base"], sh(path, "rev-parse", "HEAD")), (latest, latest))
        self.assertEqual(sh(path, "branch", "--show-current"), "feat/fresh")
        self.assertTrue((path / "new.txt").exists())
        self.assertEqual(sh(self.repo, "branch", "--show-current"), "feature")

    def test_an_explicit_base_wins_and_a_bad_one_is_refused(self):
        plan = session_git.plan_worktree(self.repo, "feat/pinned", self.worktrees, base="main")
        self.assertEqual((plan["base_label"], plan["base"]), ("main", sh(self.repo, "rev-parse", "main")))
        path = session_git.add_worktree(plan)
        self.assertFalse((path / "new.txt").exists())
        for bad in ("nope", "--upload-pack=x", ""):
            with self.subTest(bad):
                self.assertIsNotNone(session_git.plan_worktree(self.repo, "feat/x", self.worktrees, base=bad)["error"])

    def test_an_unreachable_origin_is_a_clear_error_and_creates_nothing(self):
        plan = session_git.plan_worktree(self.repo, "feat/offline", self.worktrees)
        shutil.rmtree(self.origin)
        with self.assertRaises(web.HTTPConflict) as caught:
            session_git.add_worktree(plan)
        self.assertIn("could not fetch origin", caught.exception.text)
        self.assertFalse(Path(plan["path"]).exists())
        self.assertEqual(sh(self.repo, "branch", "--list", "feat/offline"), "")


session_git_run = session_git.run


class HostGitTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.scratch = tempfile.TemporaryDirectory(prefix="gkh-")
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name).resolve()
        config = self.root / "gitconfig"
        config.write_text("[user]\n\tname = Test\n\temail = test@example.test\n[init]\n\tdefaultBranch = main\n")
        environment = patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": str(config), "GIT_CONFIG_NOSYSTEM": "1"})
        environment.start()
        self.addCleanup(environment.stop)
        self.home = self.root / "home"
        self.repo = self.home / "code" / "app"
        self.repo.mkdir(parents=True)
        sh(self.repo, "init", "-q")
        (self.repo / "a.txt").write_text("one\n")
        sh(self.repo, "add", "-A")
        sh(self.repo, "commit", "-q", "-m", "Initial")
        self.socket = self.root / "t"
        self.addCleanup(subprocess.run, ["tmux", "-S", str(self.socket), "kill-server"], capture_output=True)
        credentials = {
            "a" * 32: Device("Mac", True, restart=True, shell=True),
            "b" * 32: Device("Phone", True, shell=True),
            "c" * 32: Device("Viewer", False),
            "d" * 32: Device("Admin", True, restart=True, manage_host=True, shell=True),
        }
        self.host = Host(Tmux("tmux", {"t": str(self.socket)}, share_seconds=0), credentials, restart_db=self.root / "db.sqlite3")
        self.host.new_sessions.home = self.home
        self.client = TestClient(TestServer(create_app(self.host)))
        await self.client.start_server()
        self.addAsyncCleanup(self.client.close)

    def headers(self, token):
        return {"Authorization": f"Bearer {token * 32}"}

    async def start(self, directory, worktree=None, token="a", title="Session"):
        from uuid import uuid4
        body = {"request_id": str(uuid4()), "project": "@home", "title": title, "directory": str(directory)}
        if worktree:
            body["worktree"] = worktree
        async with self.client.post("/v1/sessions", headers=self.headers(token), json=body) as response:
            return response.status, await response.json(content_type=None) if response.status == 200 else await response.text()

    async def key(self, index=0):
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            sessions = (await response.json())["sessions"]
        return sessions[index]

    def query(self, session, **more):
        return {"socket": session["socket"], "id": session["id"], "generation": session["generation"], **more}

    async def test_worktree_settings_new_session_changes_commit_and_remove(self):
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            inventory = await response.json()
        self.assertEqual(inventory["worktree_root"], str(self.home / "Repositories" / "_worktrees"))
        self.assertFalse(inventory["worktree_root_custom"])

        # Only a host administrator may change where worktrees go.
        route = "/v1/host-settings"
        target = self.root / "trees"
        async with self.client.post(route, headers=self.headers("a"), json={"worktree_root": str(target)}) as response:
            self.assertEqual(response.status, 403)
        async with self.client.post(route, headers=self.headers("d"), json={"worktree_root": "relative"}) as response:
            self.assertEqual(response.status, 400)
        async with self.client.post(route, headers=self.headers("d"), json={"worktree_root": str(target)}) as response:
            self.assertEqual(response.status, 200, await response.text())
            self.assertEqual((await response.json())["worktree_root"], str(target))
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            self.assertTrue((await response.json())["worktree_root_custom"])

        # The plan the New Session sheet shows.
        plan_query = {"project": "@home", "path": str(self.repo / "src" if (self.repo / "src").exists() else self.repo),
                      "branch": "claude/try-it"}
        async with self.client.get("/v1/worktree-plan", headers=self.headers("a"), params=plan_query) as response:
            plan = await response.json()
        self.assertEqual((plan["base_branch"], plan["path"], plan["error"]),
                         ("main", str(target / "app" / "claude-try-it"), None))
        async with self.client.get("/v1/worktree-plan", headers=self.headers("c"), params=plan_query) as response:
            self.assertEqual(response.status, 403)

        status, started = await self.start(self.repo, {"branch": "claude/try-it"})
        self.assertEqual(status, 200, started)
        worktree = target / "app" / "claude-try-it"
        self.assertEqual(sh(worktree, "branch", "--show-current"), "claude/try-it")
        status, again = await self.start(self.repo, {"branch": "claude/try-it"})
        self.assertEqual(status, 409)
        self.assertIn("already exists", again)
        status, _ = await self.start(self.repo, {"branch": "bad name"})
        self.assertEqual(status, 409)

        session = None
        for _ in range(60):
            session = next((item for item in [await self.key(i) for i in range(1)] if item), None)
            if session.get("branch"):
                break
            await asyncio.sleep(0.1)
        self.assertEqual((session["branch"], session["worktree"]), ("claude/try-it", True))

        # Viewers have no Changes view.
        async with self.client.get("/v1/session-git", headers=self.headers("c"), params=self.query(session)) as response:
            self.assertEqual(response.status, 403)
        (worktree / "a.txt").write_text("one\ntwo\n")
        (worktree / "n.txt").write_text("n\n")
        async with self.client.get("/v1/session-git", headers=self.headers("a"), params=self.query(session)) as response:
            summary = await response.json()
        self.assertEqual((summary["branch"], summary["base"], summary["worktree"]), ("claude/try-it", "main", True))
        self.assertEqual({(item["path"], item["area"]) for item in summary["files"]},
                         {("a.txt", "unstaged"), ("n.txt", "untracked")})
        async with self.client.get("/v1/session-git-diff", headers=self.headers("a"),
                                   params=self.query(session, file="a.txt", area="unstaged")) as response:
            diff = await response.json()
        self.assertEqual([line["kind"] for line in diff["hunks"][0]["lines"]], ["context", "add"])
        async with self.client.get("/v1/session-git-diff", headers=self.headers("a"),
                                   params=self.query(session, file="../x", area="untracked")) as response:
            self.assertEqual(response.status, 409)

        commit = "/v1/session-git-commit"
        async with self.client.post(commit, headers=self.headers("a"), params=self.query(session), json={"message": ""}) as response:
            self.assertEqual(response.status, 400)
        async with self.client.post(commit, headers=self.headers("a"), params=self.query(session),
                                    json={"message": "Add two"}) as response:
            self.assertEqual(response.status, 200, await response.text())
        self.assertEqual(sh(worktree, "log", "-1", "--format=%s"), "Add two")
        self.assertEqual(sh(self.repo, "log", "-1", "--format=%s"), "Initial")

        # Removal: a device that may type but not close cannot remove; unpushed commits need confirmation to drop the branch.
        remove = "/v1/session-worktree-remove"
        async with self.client.post(remove, headers=self.headers("b"), params=self.query(session), json={}) as response:
            self.assertEqual(response.status, 403)
        (worktree / "late.txt").write_text("late\n")
        async with self.client.post(remove, headers=self.headers("a"), params=self.query(session), json={}) as response:
            refused = await response.json()
            self.assertEqual((response.status, refused["refused"], refused["dirty"]), (409, "uncommitted", 1))
        self.assertTrue(worktree.exists())
        async with self.client.post(remove, headers=self.headers("a"), params=self.query(session),
                                    json={"force": True, "delete_branch": True}) as response:
            refused = await response.json()
            self.assertEqual((response.status, refused["refused"], refused["unpushed"]), (409, "unpushed", 1))
        self.assertTrue(worktree.exists())
        async with self.client.post(remove, headers=self.headers("a"), params=self.query(session),
                                    json={"force": True}) as response:
            done = await response.json()
            self.assertEqual((response.status, done["removed"], done["branch_kept"]), (200, True, True))
        self.assertFalse(worktree.exists())
        self.assertIn("claude/try-it", sh(self.repo, "branch", "--list", "claude/try-it"))
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            self.assertEqual((await response.json())["sessions"], [])

    async def test_removing_a_worktree_by_path_waits_for_the_session_and_clean_files(self):
        status, started = await self.start(self.repo, {"branch": "feat/by-path"})
        self.assertEqual(status, 200, started)
        worktree = self.home / "Repositories" / "_worktrees" / "app" / "feat-by-path"
        self.assertTrue(worktree.is_dir())
        remove = "/v1/worktrees/remove"
        body = {"path": str(worktree)}
        async with self.client.post(remove, headers=self.headers("c"), json=body) as response:
            self.assertEqual(response.status, 403)
        async with self.client.post(remove, headers=self.headers("a"), json={"path": str(self.repo)}) as response:
            self.assertEqual(response.status, 404)
        # Never while a session runs in it.
        async with self.client.post(remove, headers=self.headers("a"), json=body) as response:
            self.assertEqual(response.status, 409)
            self.assertIn("still running", await response.text())
        self.assertTrue(worktree.is_dir())
        session = await self.key()
        async with self.client.post("/v1/session-close", headers=self.headers("a"), params=self.query(session)) as response:
            self.assertIn(response.status, (200, 204), await response.text())
        # Ended, but with uncommitted work: refused until forced.
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            offered = (await response.json())["recoverable"]
        self.assertEqual([item["worktree"] for item in offered], [{"branch": "feat/by-path", "path": str(worktree)}])
        (worktree / "late.txt").write_text("late\n")
        async with self.client.post(remove, headers=self.headers("a"), json=body) as response:
            refused = await response.json()
            self.assertEqual((response.status, refused["refused"], refused["dirty"]), (409, "uncommitted", 1))
        self.assertTrue(worktree.is_dir())
        (worktree / "late.txt").unlink()
        async with self.client.post(remove, headers=self.headers("a"), json=body) as response:
            done = await response.json()
            self.assertEqual((response.status, done["removed"], done["branch_kept"]), (200, True, True))
        self.assertFalse(worktree.exists())
        async with self.client.get("/v1/sessions", headers=self.headers("a")) as response:
            self.assertEqual((await response.json())["recoverable"], [])
        self.assertIn("feat/by-path", sh(self.repo, "branch", "--list", "feat/by-path"))

    async def test_a_phone_may_start_a_worktree_but_a_viewer_may_not(self):
        status, started = await self.start(self.repo, {"branch": "from-phone"}, token="b")
        self.assertEqual(status, 200, started)
        async with self.client.post("/v1/sessions", headers=self.headers("c"), json={
                "request_id": "0" * 32, "project": "@home", "title": "x", "directory": str(self.repo),
                "worktree": {"branch": "nope"}}) as response:
            self.assertIn(response.status, {400, 403})
        self.assertFalse(Path(self.home, "Repositories", "_worktrees", "app", "nope").exists())

    async def test_not_a_repository_is_a_clear_error(self):
        plain = self.home / "plain"
        plain.mkdir()
        status, message = await self.start(plain, {"branch": "x"})
        self.assertEqual(status, 409)
        self.assertIn("not inside a git repository", message)

    async def test_any_session_in_a_repository_shows_its_branch_and_changes(self):
        status, started = await self.start(self.repo)
        self.assertEqual(status, 200, started)
        session = None
        for _ in range(60):
            session = await self.key()
            if session.get("branch"):
                break
            await asyncio.sleep(0.1)
        self.assertEqual((session["branch"], session["worktree"]), ("main", False))
        async with self.client.post("/v1/session-worktree-remove", headers=self.headers("a"), params=self.query(session),
                                    json={}) as response:
            self.assertEqual(response.status, 409)
        (self.repo / "x.txt").write_text("x\n")
        async with self.client.post("/v1/session-git-push", headers=self.headers("a"), params=self.query(session),
                                    json={"arguments_prefix": ["-c", "core.pager=evil"], "environment": {}}) as response:
            self.assertEqual(response.status, 400)
        async with self.client.get("/v1/session-git", headers=self.headers("a"), params=self.query(session)) as response:
            summary = await response.json()
        self.assertFalse(summary["worktree"])
        self.assertEqual(summary["files"][0]["path"], "x.txt")

    async def test_restoring_a_worktree_session_keeps_its_worktree(self):
        status, started = await self.start(self.repo, {"branch": "restorable"})
        self.assertEqual(status, 200, started)
        row = self.host.restarts.db.execute("SELECT id, launch_directory, worktree FROM new_sessions").fetchone()
        self.assertEqual(Path(row[1]).name, "restorable")
        self.assertEqual(__import__("json").loads(row[2])["branch"], "restorable")


if __name__ == "__main__":
    unittest.main()
