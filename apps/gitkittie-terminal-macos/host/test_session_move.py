"""Moving an idle agent session to another host: pack, relay, restore.

The two halves are tested with real git against temporary repositories (a bare origin and two clones that stand
for the two hosts), then end to end through two real host apps on different state folders, with this test
acting as the client that relays the package. Nothing here talks to a network; a real transfer between two
machines is the one thing not run."""

import hashlib
import io
import json
import os
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

from aiohttp import web
from aiohttp.test_utils import TestClient, TestServer

import agent_launch
import agent_mode
import conversations
import new_sessions
import session_move
from new_sessions import NewSessions, Project
from session_move import Refused
from terminal_host import Device, Host, Tmux, create_app

SESSION = "0b3c1d7e-5f2a-4c8d-9e1f-a1b2c3d4e5f6"
THREAD = "019a2b3c-4d5e-7f60-8a9b-0c1d2e3f4a5b"
RULE = "─" * 100
IDLE_SCREEN = f"\n{RULE}\n❯ \n{RULE}\n  Opus 5.5 · 7d 10%\n  ⏸ plan mode on (shift+tab to cycle)\n"
DRAFT_SCREEN = IDLE_SCREEN.replace("❯ \n", "❯ fix the build\n")
BUSY_SCREEN = IDLE_SCREEN.replace("(shift+tab to cycle)", "· esc to interrupt")


def git(folder, *arguments, check=True):
    done = subprocess.run(["git", "-C", str(folder), *arguments], capture_output=True)
    if check and done.returncode:
        raise AssertionError(done.stderr.decode())
    return done.stdout.decode().strip()


def script(path, body):
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(0o755)


class RepositoryCase(unittest.TestCase):
    """A bare origin and two clones, each in the usual place under its own home folder."""

    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="gkt-move-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        config = self.root / "gitconfig"
        config.write_text("[user]\n\tname = Test\n\temail = test@example.test\n[init]\n\tdefaultBranch = main\n"
                          "[commit]\n\tgpgsign = false\n[protocol \"file\"]\n\tallow = always\n")
        environment = patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": str(config), "GIT_CONFIG_NOSYSTEM": "1"})
        environment.start()
        self.addCleanup(environment.stop)
        self.origin = self.root / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.origin)], check=True)
        seed = self.root / "seed"
        subprocess.run(["git", "clone", "-q", str(self.origin), str(seed)], check=True, capture_output=True)
        (seed / "a.txt").write_text("one\ntwo\nthree\nfour\nfive\n")
        (seed / "b.bin").write_bytes(bytes(range(256)) * 4)
        (seed / "c.txt").write_text("to be deleted\n")
        (seed / "run.sh").write_text("#!/bin/sh\necho hi\n")
        git(seed, "add", "-A")
        git(seed, "commit", "-q", "-m", "Initial")
        git(seed, "push", "-q", "origin", "main")
        self.seed = seed
        self.source_home, self.target_home = self.root / "source-home", self.root / "target-home"
        self.source = self.source_home / "Repositories" / "app"
        self.target = self.target_home / "Repositories" / "app"
        for clone in (self.source, self.target):
            clone.parent.mkdir(parents=True)
            subprocess.run(["git", "clone", "-q", str(self.origin), str(clone)], check=True, capture_output=True)
        for home in (self.source_home, self.target_home):
            (home / ".claude").mkdir(parents=True, exist_ok=True)
            (home / ".codex").mkdir(parents=True, exist_ok=True)
            (home / ".claude.json").write_text(json.dumps({"oauthAccount": {"organizationName": "Team"}}))
            (home / ".codex" / "auth.json").write_text("{}")
        self.stage = self.root / "stage"
        self.worktrees = self.root / "target-worktrees"

    # A branch with two commits and every kind of work in progress.
    def work_in_progress(self, repo=None):
        repo = repo or self.source
        git(repo, "switch", "-q", "-c", "feature/login")
        (repo / "one.txt").write_text("first\n")
        git(repo, "add", "one.txt")
        git(repo, "commit", "-q", "-m", "First")
        (repo / "two.txt").write_text("second\n")
        git(repo, "add", "two.txt")
        git(repo, "commit", "-q", "-m", "Second")
        (repo / "a.txt").write_text("ONE\ntwo\nthree\nfour\nfive\n")
        git(repo, "add", "a.txt")
        (repo / "a.txt").write_text("ONE\ntwo\nTHREE\nfour\nfive\n")
        (repo / "b.bin").write_bytes(os.urandom(5000))
        (repo / "c.txt").unlink()
        (repo / "run.sh").chmod(0o755)
        (repo / "new.txt").write_text("untracked\n")
        (repo / "new.bin").write_bytes(b"\x00\x01\xff" * 300)
        (repo / "deep" / "er").mkdir(parents=True)
        (repo / "deep" / "er" / "x.txt").write_text("nested\n")
        (repo / ".gitignore").write_text("ignored.log\n")
        (repo / "ignored.log").write_text("never moves\n")

    def transcript(self, home, folder=None):
        path = home / ".claude" / "projects" / conversations.project_slug(folder or self.source) / f"{SESSION}.jsonl"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('{"type":"user"}\n{"type":"assistant"}\n')
        return path

    def description(self, **changes):
        return {"tool": "claude", "id": SESSION, "name": "Refactor", "model": "sonnet", "permissions": "plan",
                "account": ".claude", **changes}

    def pack(self, folder=None, full=False, **options):
        folder = folder or self.source
        transcript = self.transcript(self.source_home, folder)
        return session_move.pack(folder, move_id=uuid4().hex, staging=self.stage / uuid4().hex, session=self.description(),
                                 transcripts=[(transcript.name, transcript)], source_name="Source", full=full, **options)

    def receive(self, packed):
        return session_move.unpack(packed["file"], self.root / f"un-{uuid4().hex}")

    def unpacked(self, packed):
        destination = self.root / f"un-{uuid4().hex}"
        return destination, session_move.unpack(packed["file"], destination)

    def repo_state(self, folder):
        return {"head": git(folder, "rev-parse", "HEAD"), "branch": git(folder, "branch", "--show-current"),
                "branches": git(folder, "branch", "--format=%(refname)"), "status": git(folder, "status", "--porcelain=v1", "-uall"),
                "index": git(folder, "write-tree"), "work": session_move.tree_of_working_directory(folder),
                "refs": git(folder, "for-each-ref", "--format=%(refname)"), "log": git(folder, "log", "--format=%H %s")}


class PackAndRestoreTests(RepositoryCase):
    def test_the_whole_state_round_trips_and_the_source_is_not_touched(self):
        self.work_in_progress()
        before = self.repo_state(self.source)
        packed = self.pack()
        self.assertEqual(self.repo_state(self.source), before)
        self.assertNotIn("refs/gitkittie", git(self.source, "for-each-ref"))
        manifest = packed["manifest"]
        self.assertEqual(manifest["repo"]["branch"], "feature/login")
        self.assertEqual((manifest["wip"]["staged"], manifest["wip"]["unstaged"], manifest["wip"]["untracked"]), (1, 4, 4))
        self.assertEqual(manifest["repo"]["base"], git(self.source, "rev-parse", "origin/main"))
        staging, read = self.unpacked(packed)
        restored = session_move.restore_repository(self.target, staging, read, self.worktrees)
        worktree = restored.worktree
        self.assertEqual(restored.branch, "feature/login")
        self.assertEqual(worktree, (self.worktrees / "app" / "feature-login").resolve())
        after = self.repo_state(worktree)
        self.assertEqual((after["head"], after["index"], after["work"], after["log"]),
                         (before["head"], before["index"], before["work"], before["log"]))
        self.assertEqual(sorted(after["status"].splitlines()), sorted(before["status"].splitlines()))
        for name in ("a.txt", "b.bin", "new.txt", "new.bin", "deep/er/x.txt", "run.sh"):
            self.assertEqual((worktree / name).read_bytes(), (self.source / name).read_bytes(), name)
        self.assertFalse((worktree / "c.txt").exists())
        self.assertTrue(os.access(worktree / "run.sh", os.X_OK))
        self.assertFalse((worktree / "ignored.log").exists())
        # The target's own checkout and temporary refs are as they were.
        self.assertEqual(git(self.target, "branch", "--show-current"), "main")
        self.assertEqual(git(self.target, "status", "--porcelain"), "")
        self.assertNotIn("refs/gitkittie", git(self.target, "for-each-ref"))

    def test_a_clean_branch_moves_without_any_work_in_progress(self):
        git(self.source, "switch", "-q", "-c", "clean")
        (self.source / "x.txt").write_text("x\n")
        git(self.source, "add", "-A")
        git(self.source, "commit", "-q", "-m", "X")
        packed = self.pack()
        self.assertEqual(packed["manifest"]["wip"]["work_commit"], None)
        staging, read = self.unpacked(packed)
        restored = session_move.restore_repository(self.target, staging, read, self.worktrees)
        self.assertEqual(git(restored.worktree, "status", "--porcelain"), "")
        self.assertEqual(git(restored.worktree, "rev-parse", "HEAD"), git(self.source, "rev-parse", "HEAD"))

    def test_nothing_to_bundle_when_the_branch_is_at_the_base_and_clean(self):
        packed = self.pack()
        self.assertFalse(packed["manifest"]["bundle"])
        staging, read = self.unpacked(packed)
        restored = session_move.restore_repository(self.target, staging, read, self.worktrees)
        self.assertEqual(git(restored.worktree, "rev-parse", "HEAD"), git(self.source, "rev-parse", "HEAD"))

    def test_a_target_without_the_base_commit_is_told_and_a_full_package_works(self):
        (self.seed / "later.txt").write_text("later\n")
        git(self.seed, "add", "-A")
        git(self.seed, "commit", "-q", "-m", "Later")
        git(self.seed, "push", "-q", "origin", "main")
        git(self.source, "pull", "-q")
        self.work_in_progress()
        packed = self.pack()
        base = packed["manifest"]["repo"]["base"]
        self.assertEqual(base, git(self.source, "rev-parse", "origin/main"))
        self.assertFalse(session_move.has_commit(self.target, base))
        staging, read = self.unpacked(packed)
        with self.assertRaises(Refused) as caught:
            session_move.restore_repository(self.target, staging, read, self.worktrees)
        self.assertIn("lacks commits", caught.exception.message)
        # The failed attempt left nothing behind.
        self.assertEqual(git(self.target, "worktree", "list", "--porcelain").count("worktree "), 1)
        self.assertEqual(git(self.target, "branch", "--format=%(refname)"), "refs/heads/main")
        self.assertNotIn("refs/gitkittie", git(self.target, "for-each-ref"))
        full = self.pack(full=True)
        self.assertIsNone(full["manifest"]["repo"]["base"])
        staging, read = self.unpacked(full)
        restored = session_move.restore_repository(self.target, staging, read, self.worktrees)
        self.assertEqual(session_move.tree_of_working_directory(restored.worktree), self.repo_state(self.source)["work"])

    def test_a_taken_branch_name_gets_a_suffix(self):
        self.work_in_progress()
        git(self.target, "branch", "feature/login")
        staging, read = self.unpacked(self.pack())
        restored = session_move.restore_repository(self.target, staging, read, self.worktrees)
        self.assertEqual(restored.branch, "feature/login-2")
        self.assertEqual(restored.worktree.name, "feature-login-2")
        self.assertEqual(git(self.target, "rev-parse", "feature/login"), git(self.target, "rev-parse", "main"))

    def test_a_detached_head_gets_a_generated_branch(self):
        git(self.source, "checkout", "-q", "--detach")
        (self.source / "d.txt").write_text("d\n")
        packed = self.pack()
        self.assertIsNone(packed["manifest"]["repo"]["branch"])
        staging, read = self.unpacked(packed)
        restored = session_move.restore_repository(self.target, staging, read, self.worktrees)
        self.assertTrue(restored.branch.startswith("claude/moved-"))
        self.assertEqual((restored.worktree / "d.txt").read_text(), "d\n")

    def test_a_session_started_in_a_subfolder_remembers_it(self):
        self.work_in_progress()
        folder = self.source / "deep" / "er"
        packed = self.pack(folder=folder)
        self.assertEqual(packed["manifest"]["repo"]["subdir"], "deep/er")

    def test_a_failure_while_applying_removes_exactly_what_was_made(self):
        self.work_in_progress()
        staging, read = self.unpacked(self.pack())
        untouched = self.repo_state(self.target)
        with patch.object(session_move, "apply_work", side_effect=Refused("boom")), self.assertRaises(Refused):
            session_move.restore_repository(self.target, staging, read, self.worktrees)
        self.assertEqual(self.repo_state(self.target), untouched)
        self.assertEqual(git(self.target, "worktree", "list", "--porcelain").count("worktree "), 1)
        self.assertFalse((self.worktrees / "app" / "feature-login").exists())

    def test_a_mismatch_after_applying_is_caught_not_kept(self):
        self.work_in_progress()
        staging, read = self.unpacked(self.pack())
        real = session_move.tree_of_working_directory
        with patch.object(session_move, "tree_of_working_directory", lambda *a, **k: "0" * 40):
            with self.assertRaises(Refused) as caught:
                session_move.restore_repository(self.target, staging, read, self.worktrees)
        self.assertIn("identical", caught.exception.message)
        self.assertFalse((self.worktrees / "app" / "feature-login").exists())
        self.assertEqual(git(self.target, "branch", "--format=%(refname)"), "refs/heads/main")
        self.assertIsNotNone(real)

    def test_a_package_is_refused_over_the_size_limit_with_the_size_named(self):
        self.work_in_progress()
        with patch.object(session_move, "MAX_PACKAGE", 1024):
            with self.assertRaises(Refused) as caught:
                self.pack()
        self.assertIn("MB", caught.exception.message)
        self.assertEqual(list(self.stage.glob("*/package.tar")), [])

    def test_too_large_a_conversation_is_refused(self):
        with patch.object(session_move, "MAX_TRANSCRIPT", 5), self.assertRaises(Refused) as caught:
            self.pack()
        self.assertIn("conversation", caught.exception.message)


class RefusalTests(RepositoryCase):
    def refused(self, folder=None, text=None):
        with self.assertRaises(Refused) as caught:
            self.pack(folder=folder)
        if text:
            self.assertIn(text, caught.exception.message)
        return caught.exception.message

    def test_a_folder_that_is_not_a_repository(self):
        plain = self.root / "plain"
        plain.mkdir()
        with self.assertRaises(Refused) as caught:
            session_move.preflight(plain)
        self.assertIn("not in a git repository", caught.exception.message)

    def test_a_repository_without_commits(self):
        empty = self.root / "empty"
        empty.mkdir()
        git(empty, "init", "-q")
        with self.assertRaises(Refused) as caught:
            session_move.preflight(empty)
        self.assertIn("no commits", caught.exception.message)

    def test_a_repository_with_a_submodule_even_a_dirty_one(self):
        git(self.source, "-c", "protocol.file.allow=always", "submodule", "add", "-q", str(self.origin), "vendor")
        git(self.source, "commit", "-q", "-m", "Add submodule")
        (self.source / "vendor" / "stray.txt").write_text("dirty submodule\n")
        self.refused(text="submodules")
        self.assertEqual(list(self.stage.glob("*/*")), [])

    def test_a_gitmodules_file_alone_is_enough(self):
        (self.source / ".gitmodules").write_text("")
        self.refused(text="submodules")

    def test_lfs(self):
        (self.source / ".gitattributes").write_text("*.psd filter=lfs diff=lfs merge=lfs -text\n")
        git(self.source, "add", ".gitattributes")
        self.refused(text="LFS")

    def test_merge_conflicts_and_operations_in_progress(self):
        git(self.source, "switch", "-q", "-c", "left")
        (self.source / "a.txt").write_text("left\n")
        git(self.source, "commit", "-q", "-am", "Left")
        git(self.source, "switch", "-q", "main")
        git(self.source, "switch", "-q", "-c", "right")
        (self.source / "a.txt").write_text("right\n")
        git(self.source, "commit", "-q", "-am", "Right")
        git(self.source, "merge", "left", check=False)
        self.refused(text="in progress")
        git(self.source, "merge", "--abort")
        git(self.source, "checkout", "-q", "left")
        git(self.source, "stash", "-q", "--include-untracked", check=False)

    def test_unmerged_paths_without_a_merge_marker(self):
        git(self.source, "switch", "-q", "-c", "left")
        (self.source / "a.txt").write_text("left\n")
        git(self.source, "commit", "-q", "-am", "Left")
        git(self.source, "switch", "-q", "main")
        (self.source / "a.txt").write_text("main\n")
        git(self.source, "commit", "-q", "-am", "Main")
        git(self.source, "merge", "left", check=False)
        git_dir = Path(git(self.source, "rev-parse", "--absolute-git-dir"))
        (git_dir / "MERGE_HEAD").unlink()
        self.refused(text="conflicts")

    def test_too_many_changed_files(self):
        for number in range(session_move.session_git.MAX_FILES + 1):
            (self.source / f"f{number}.txt").write_text("x")
        self.refused(text="too many")


class IdleTests(unittest.TestCase):
    def test_idle_at_an_empty_prompt(self):
        for state in (None, "idle", "done"):
            self.assertIsNone(session_move.idle_problem("claude", state, 0, None, IDLE_SCREEN))

    def test_a_busy_agent_is_refused(self):
        self.assertIn("working", session_move.idle_problem("claude", "running", 0, None, IDLE_SCREEN))
        self.assertIn("working", session_move.idle_problem("claude", "idle", 2, None, IDLE_SCREEN))
        self.assertIn("working", session_move.idle_problem("claude", "idle", 0, None, BUSY_SCREEN))
        self.assertIn("working", session_move.idle_problem("claude", "idle", 0, None, IDLE_SCREEN, busy_by_process=True))
        self.assertIn("answer", session_move.idle_problem("claude", "waiting-for-input", 0, None, IDLE_SCREEN))

    def test_a_pending_approval_text_in_the_prompt_or_an_unreadable_screen(self):
        self.assertIn("permission", session_move.idle_problem("claude", "idle", 0, {"id": "x"}, IDLE_SCREEN))
        self.assertIn("not sent", session_move.idle_problem("claude", "idle", 0, None, DRAFT_SCREEN))
        self.assertIn("could not read", session_move.idle_problem("claude", "idle", 0, None, None))
        self.assertIn("not showing", session_move.idle_problem("claude", "idle", 0, None, "$ ls\n"))

    def test_codex(self):
        idle = "\n› Ask Codex to do anything\n\n  gpt-5.1-codex high · ~/app\n"
        self.assertIsNone(session_move.idle_problem("codex", "idle", 0, None, idle))
        self.assertIsNotNone(session_move.idle_problem("codex", "idle", 0, None, idle.replace("Ask Codex to do anything", "half typed")))
        self.assertIsNotNone(session_move.idle_problem("codex", "idle", 0, None, "nothing"))


class TranscriptTests(RepositoryCase):
    def moved(self, **changes):
        self.work_in_progress()
        packed = self.pack()
        staging, manifest = self.unpacked(packed)
        return staging, manifest

    def test_the_claude_project_folder_is_the_slug_of_the_new_path(self):
        self.assertEqual(conversations.project_slug(Path("/Users/me/Repositories/_worktrees/My Repo/claude-fix.login")),
                         "-Users-me-Repositories--worktrees-My-Repo-claude-fix-login")
        staging, manifest = self.moved()
        launch = (self.worktrees / "app" / "feature-login")
        launch.mkdir(parents=True)
        created = session_move.place_transcript(manifest, staging, self.target_home, ".claude", launch)
        expected = self.target_home / ".claude" / "projects" / conversations.project_slug(launch.resolve()) / f"{SESSION}.jsonl"
        self.assertEqual(created, [expected])
        self.assertEqual(expected.read_text(), '{"type":"user"}\n{"type":"assistant"}\n')
        self.assertEqual(oct(expected.stat().st_mode & 0o777), "0o600")

    def test_claude_subagent_files_come_along(self):
        folder = self.source_home / ".claude" / "projects" / conversations.project_slug(self.source) / SESSION / "subagents"
        folder.mkdir(parents=True)
        (folder / "agent-1.jsonl").write_text("{}\n")
        transcript = self.transcript(self.source_home)
        files = session_move.claude_files(transcript, SESSION)
        self.assertEqual([name for name, _ in files], [f"{SESSION}.jsonl", f"{SESSION}/subagents/agent-1.jsonl"])
        packed = session_move.pack(self.source, move_id=uuid4().hex, staging=self.stage / "s", session=self.description(),
                                   transcripts=files, source_name="Source")
        staging, manifest = self.unpacked(packed)
        launch = self.worktrees / "w"
        launch.mkdir(parents=True)
        created = session_move.place_transcript(manifest, staging, self.target_home, ".claude", launch)
        self.assertEqual(len(created), 2)
        self.assertTrue(all(file.is_file() for file in created))

    def test_a_newer_conversation_already_there_is_kept(self):
        staging, manifest = self.moved()
        launch = self.worktrees / "w"
        launch.mkdir(parents=True)
        target = self.target_home / ".claude" / "projects" / conversations.project_slug(launch.resolve()) / f"{SESSION}.jsonl"
        target.parent.mkdir(parents=True)
        target.write_text("a much longer and newer conversation that stays\n" * 5)
        future = target.stat().st_mtime + 1000
        os.utime(target, (future, future))
        self.assertEqual(session_move.place_transcript(manifest, staging, self.target_home, ".claude", launch), [])
        self.assertIn("stays", target.read_text())

    def test_an_unknown_account_and_a_linked_folder_are_refused_and_leave_nothing(self):
        staging, manifest = self.moved()
        launch = self.worktrees / "w"
        launch.mkdir(parents=True)
        with self.assertRaises(Refused):
            session_move.place_transcript(manifest, staging, self.target_home, ".claude-nobody", launch)
        (self.target_home / ".claude" / "projects").mkdir()
        (self.target_home / ".claude" / "projects" / conversations.project_slug(launch.resolve())).symlink_to(self.root)
        with self.assertRaises(Refused):
            session_move.place_transcript(manifest, staging, self.target_home, ".claude", launch)
        self.assertEqual(list(self.root.glob("*.jsonl")), [])

    def test_a_codex_rollout_goes_to_its_dated_folder_of_the_chosen_account(self):
        rollout = self.source_home / ".codex" / "sessions" / "2026" / "12" / "05" / f"rollout-2026-12-05T10-11-12-{THREAD}.jsonl"
        rollout.parent.mkdir(parents=True)
        rollout.write_text('{"type":"session_meta","payload":{"cwd":"/old"}}\n')
        self.assertEqual(session_move.codex_identity(rollout, self.source_home), (THREAD, ".codex", "2026/12/05"))
        description = self.description(tool="codex", id=THREAD, account=".codex", dated="2026/12/05", model="gpt-5.1-codex",
                                       permissions="ask")
        packed = session_move.pack(self.source, move_id=uuid4().hex, staging=self.stage / "c", session=description,
                                   transcripts=[(rollout.name, rollout)], source_name="Source")
        staging, manifest = self.unpacked(packed)
        launch = self.worktrees / "w"
        launch.mkdir(parents=True)
        created = session_move.place_transcript(manifest, staging, self.target_home, ".codex", launch)
        self.assertEqual(created, [self.target_home / ".codex" / "sessions" / "2026" / "12" / "05" / rollout.name])
        self.assertEqual(conversations.locate_codex(self.target_home, THREAD), created[0].resolve())


class PackageSafetyTests(RepositoryCase):
    def tar(self, entries, manifest=None):
        path = self.root / f"bad-{uuid4().hex}.tar"
        with tarfile.open(path, "w") as archive:
            for name, data, kind in entries:
                info = tarfile.TarInfo(name)
                info.type = kind
                if kind == tarfile.SYMTYPE:
                    info.linkname = "/etc/passwd"
                info.size = len(data) if kind == tarfile.REGTYPE else 0
                archive.addfile(info, io.BytesIO(data) if kind == tarfile.REGTYPE else None)
        return path

    def test_unexpected_entries_are_not_extracted(self):
        for name, kind in (("../evil", tarfile.REGTYPE), ("/abs", tarfile.REGTYPE), ("transcript/../x", tarfile.REGTYPE),
                           ("other.txt", tarfile.REGTYPE), ("transcript/link", tarfile.SYMTYPE), ("transcript/dir", tarfile.DIRTYPE)):
            with self.subTest(name), self.assertRaises(Refused):
                session_move.unpack(self.tar([(name, b"x", kind)]), self.root / f"x-{uuid4().hex}")
        self.assertFalse((self.root / "evil").exists())

    def test_a_package_that_does_not_match_its_manifest_is_refused(self):
        self.work_in_progress()
        packed = self.pack()
        with tarfile.open(packed["file"]) as archive:
            members = {member.name: archive.extractfile(member).read() for member in archive}
        altered = self.tar([(name, data, tarfile.REGTYPE) for name, data in members.items()] +
                           [(f"transcript/{SESSION}-extra.jsonl", b"surprise", tarfile.REGTYPE)])
        with self.assertRaises(Refused) as caught:
            session_move.unpack(altered, self.root / "y")
        self.assertIn("manifest", caught.exception.message)

    def test_a_manifest_with_hostile_values_is_refused(self):
        self.work_in_progress()
        manifest = self.pack()["manifest"]
        session_move.check_manifest(manifest)
        for path, value in ((("session", "permissions"), "rm -rf"), (("session", "model"), "a b; c"),
                            (("session", "account"), "../.claude"), (("session", "id"), "not-a-uuid"),
                            (("repo", "head"), "HEAD"), (("repo", "subdir"), "../../etc"), (("repo", "subdir"), "/etc"),
                            (("session", "tool"), "bash"), (("session", "name"), "x" * 200)):
            with self.subTest(path):
                changed = json.loads(json.dumps(manifest))
                changed[path[0]][path[1]] = value
                with self.assertRaises(Refused):
                    session_move.check_manifest(changed)
        changed = json.loads(json.dumps(manifest))
        changed["transcripts"][0]["name"] = "../x.jsonl"
        with self.assertRaises(Refused):
            session_move.check_manifest(changed)


class FindRepositoryTests(RepositoryCase):
    def test_the_clone_is_found_by_its_remote_in_the_usual_places(self):
        self.work_in_progress()
        manifest = self.pack()["manifest"]
        other = self.target_home / "Repositories" / "other"
        other.mkdir()
        subprocess.run(["git", "init", "-q", str(other)], check=True)
        deeper = self.target_home / "Repositories" / "_apps" / "app2"
        deeper.parent.mkdir()
        subprocess.run(["git", "clone", "-q", str(self.origin), str(deeper)], check=True, capture_output=True)
        found = session_move.find_repositories(manifest["repo"], home=self.target_home)
        self.assertEqual(sorted(found), sorted([self.target, deeper]))

    def test_a_linked_worktree_leads_to_its_main_checkout(self):
        manifest = self.pack()["manifest"]
        linked = self.root / "elsewhere" / "linked"
        git(self.target, "worktree", "add", "-q", "-b", "side", str(linked))
        found = session_move.find_repositories(manifest["repo"], hints=[linked], home=self.root / "nowhere")
        self.assertEqual(found, [self.target])

    def test_no_clone_means_no_candidates_and_a_different_repository_is_not_one(self):
        manifest = self.pack()["manifest"]
        empty = self.root / "empty-home"
        empty.mkdir()
        self.assertEqual(session_move.find_repositories(manifest["repo"], home=empty), [])
        stranger = self.root / "stranger"
        stranger.mkdir()
        subprocess.run(["git", "init", "-q", str(stranger)], check=True)
        git(stranger, "remote", "add", "origin", "https://example.test/else/entirely.git")
        self.assertFalse(session_move.same_repository(stranger, manifest["repo"]))

    def test_remote_forms_of_one_repository_are_equal(self):
        forms = ("git@github.com:me/app.git", "https://github.com/me/app", "ssh://git@github.com/me/app.git",
                 "https://user:token@github.com/Me/App.git/")
        self.assertEqual(len({session_move.normalize_remote(session_git_redact(form)) for form in forms}), 1)
        self.assertIsNone(session_move.normalize_remote(""))

    def test_a_repository_without_a_remote_is_matched_by_its_first_commit(self):
        solo = self.root / "solo"
        solo.mkdir()
        subprocess.run(["git", "init", "-q", str(solo)], check=True)
        (solo / "f").write_text("f")
        git(solo, "add", "-A")
        git(solo, "commit", "-q", "-m", "Root")
        clone = self.root / "solo-clone"
        subprocess.run(["git", "clone", "-q", str(solo), str(clone)], check=True, capture_output=True)
        git(clone, "remote", "remove", "origin")
        wanted = {"remote": None, "roots": session_move.root_commits(solo)}
        self.assertTrue(session_move.same_repository(clone, wanted))
        self.assertFalse(session_move.same_repository(self.source, wanted))


def session_git_redact(url):
    return session_move.session_git.redact_url(url)


# ---- Two hosts, one client ----------------------------------------------------------------------------

@unittest.skipUnless(shutil.which("tmux"), "tmux is required")
class TwoHostTests(RepositoryCase, unittest.IsolatedAsyncioTestCase):
    mac = Device("Mac", True, shell=True)
    token = {"Authorization": f"Bearer {'a' * 32}"}

    async def asyncSetUp(self):
        self.bin = self.root / "bin"
        self.bin.mkdir()
        script(self.bin / "claude", "exit 0\n")
        for patcher in (patch.object(agent_launch, "login_shell", return_value="/bin/zsh"),
                        patch.object(new_sessions, "tool_search_path", return_value=f"{self.bin}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin")):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.launched, self.fail_launch = [], False

        async def launch(sessions, identity, project_id, project, title, login, command, note=None):
            self.launched.append({"title": title, "command": command, "directory": project.directory})
            if self.fail_launch:
                raise web.HTTPServiceUnavailable(text="Could not verify the launch.")
            return sessions.record(identity, "created", session={"socket": "default", "id": "$99", "generation": "g",
                                                                 "name": title, "backend_name": f"gitkittie-{identity}"})

        patcher = patch.object(NewSessions, "launch", launch)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.sockets = {}
        self.state, self.working, self.screen = "idle", 0, IDLE_SCREEN
        self.paths = {}
        self.source_host, self.source_client = await self.start_host("source", self.source_home, self.source_home / "Repositories")
        self.target_host, self.target_client = await self.start_host("target", self.target_home, self.target_home / "Repositories")
        resolve = Tmux.resolve

        async def resolved(tmux, *args, **options):
            session = await resolve(tmux, *args, **options)
            return replace(session, agent_name="claude", agent_state=self.state, subagents_working=self.working)

        async def screen(pane):
            if self.screen is None:
                raise agent_mode.ModeError("no screen")
            return self.screen

        for patcher in (patch.object(Tmux, "resolve", resolved), patch.object(agent_mode.TmuxPane, "screen", screen),
                        patch.object(Host, "conversation_file", lambda host, session, *fields: self.paths.get(host.name))):
            patcher.start()
            self.addCleanup(patcher.stop)

    async def start_host(self, name, home, projects):
        socket = str(self.root / f"{name}.sock")
        self.addCleanup(lambda: subprocess.run(["tmux", "-S", socket, "kill-server"], capture_output=True))
        host = Host(Tmux("tmux", {"default": socket}, share_seconds=0), {"a" * 32: self.mac, "b" * 32: Device("Viewer", False)},
                    boot_id=f"boot-{name}", restart_db=self.root / f"{name}.sqlite3", name=name,
                    projects={"code": Project("Code", projects, "default")})
        host.new_sessions.home = home
        client = TestClient(TestServer(create_app(host)))
        await client.start_server()
        self.addAsyncCleanup(client.close)
        self.sockets[name] = socket
        return host, client

    def start_session(self, folder=None, name="Refactor"):
        folder = folder or self.source
        identity = uuid4().hex
        backend = f"gitkittie-{identity}"
        socket = self.sockets["source"]
        subprocess.run(["tmux", "-S", socket, "new-session", "-d", "-s", backend, "-c", str(folder), "sleep", "600"], check=True)
        subprocess.run(["tmux", "-S", socket, "set-option", "-t", backend, "@gitkittie_label", name], check=True)
        sessions = self.source_host.new_sessions
        agent = json.dumps({"tool": "claude", "model": "sonnet", "permissions": "plan", "account": None})
        with sessions.db:
            sessions.db.execute("""INSERT INTO new_sessions(id, owner, project, socket, label, result, agent, last_live_boot)
                                   VALUES (?, 'Mac', 'code', 'default', ?, '{"state": "created"}', ?, 'boot-source')""",
                                (identity, name, agent, ))
        return backend

    async def session(self, backend):
        return next(item for item in await self.source_host.tmux.sessions("default") if item.backend_name == backend)

    async def post(self, client, route, body=None, headers=None, **options):
        async with client.post(route, json=body if body is not None else {}, headers=headers or self.token, **options) as response:
            text = await response.text()
            return response.status, json.loads(text) if response.content_type == "application/json" else text

    async def pack(self, backend, **extra):
        session = await self.session(backend)
        return await self.post(self.source_client, "/v1/session-move/pack",
                               {"socket": "default", "id": session.id, "generation": session.generation, **extra})

    async def relay(self, backend, folder=None):
        """What the client does: pack, download, inspect, upload, start. Returns the start reply."""
        status, packed = await self.pack(backend)
        self.assertEqual(status, 200, packed)
        identifier = packed["transfer"]
        async with self.source_client.get(f"/v1/session-move/{identifier}/package", headers=self.token) as response:
            self.assertEqual(response.status, 200)
            data = await response.read()
        self.assertEqual((len(data), hashlib.sha256(data).hexdigest()), (packed["size"], packed["sha256"]))
        status, inspected = await self.post(self.target_client, "/v1/session-move/inspect", {"manifest": packed["manifest"]})
        self.assertEqual(status, 200, inspected)
        async with self.target_client.put(f"/v1/session-move/{identifier}/package", data=data,
                                          headers={**self.token, "X-Package-SHA256": packed["sha256"]}) as response:
            self.assertEqual(response.status, 200, await response.text())
        chosen = folder or (inspected["candidates"][0]["path"] if inspected["candidates"] else str(self.target))
        status, unpacked = await self.post(self.target_client, f"/v1/session-move/{identifier}/unpack",
                                           {"folder": chosen, "account": ".claude"})
        if status != 200:
            return packed, inspected, (status, unpacked)
        status, started = await self.post(self.target_client, f"/v1/session-move/{identifier}/start",
                                          {"request_id": uuid4().hex})
        return packed, inspected, (status, started)

    def prepare(self):
        self.work_in_progress()
        self.paths["source"] = self.transcript(self.source_home)
        self.paths["target"] = None

    def alive(self):
        result = subprocess.run(["tmux", "-S", self.sockets["source"], "list-sessions", "-F", "#{session_name}"],
                                capture_output=True, text=True)
        return result.stdout.split()

    async def test_a_session_moves_with_its_work_and_the_source_keeps_running(self):
        self.prepare()
        backend = self.start_session()
        before = self.repo_state(self.source)
        packed, inspected, (status, started) = await self.relay(backend)
        self.assertEqual(status, 200, started)
        self.assertEqual(inspected["candidates"], [{"path": str(self.target), "name": "app", "branch": "main", "has_base": True}])
        self.assertEqual(inspected["account"]["available"], True)
        worktree = Path(started["path"])
        self.assertEqual(started["branch"], "feature/login")
        self.assertEqual(worktree, self.target_home / "Repositories" / "_worktrees" / "app" / "feature-login")
        self.assertEqual(self.repo_state(self.source), before)
        self.assertEqual(self.repo_state(worktree)["work"], before["work"])
        self.assertEqual(self.repo_state(worktree)["index"], before["index"])
        self.assertEqual((worktree / "b.bin").read_bytes(), (self.source / "b.bin").read_bytes())
        copied = self.target_home / ".claude" / "projects" / conversations.project_slug(worktree) / f"{SESSION}.jsonl"
        self.assertEqual(copied.read_text(), self.paths["source"].read_text())
        self.assertEqual(self.launched[0]["command"][4],
                         f"env -u CLAUDE_CONFIG_DIR claude --resume {SESSION} --model sonnet --permission-mode plan; exec /bin/zsh -l")
        self.assertEqual((self.launched[0]["title"], self.launched[0]["directory"]), ("Refactor", worktree))
        self.assertEqual(self.alive(), [backend])
        row = self.target_host.new_sessions.db.execute(
            "SELECT launch_directory, worktree, claude_session, claude_account FROM new_sessions WHERE replaces IS NULL").fetchone()
        self.assertEqual((row[0], row[2], row[3]), (str(worktree), SESSION, ".claude"))
        recorded = json.loads(row[1])
        self.assertEqual((recorded["path"], recorded["branch"], recorded["repo_root"]), (str(worktree), "feature/login", str(self.target)))
        # The source learns where it went.
        status, _ = await self.post(self.source_client, f"/v1/session-move/{packed['transfer']}/finish", {
            "host": "target", "reference": "https://target.example/v1/attach?socket=default&id=%2499&generation=g",
            "session": {"socket": "default", "id": (await self.session(backend)).id,
                        "generation": (await self.session(backend)).generation}})
        self.assertEqual(status, 200)
        async with self.source_client.get("/v1/sessions", headers=self.token) as response:
            listing = {item["backend_name"]: item for item in (await response.json())["sessions"]}
            self.assertTrue(response.status == 200)
        self.assertEqual(listing[backend]["moved_to"]["host"], "target")
        self.assertEqual(self.alive(), [backend])
        # Both hosts clean their staging folders.
        self.assertEqual(list((self.source_host.moves.root).glob("*")), [])

    async def test_inventory_announces_the_capability_only_to_devices_with_control(self):
        async with self.source_client.get("/v1/sessions", headers=self.token) as response:
            self.assertTrue((await response.json())["session_move"])
        async with self.source_client.get("/v1/sessions", headers={"Authorization": f"Bearer {'b' * 32}"}) as response:
            self.assertFalse((await response.json())["session_move"])

    async def test_a_busy_agent_a_draft_and_an_unreadable_screen_are_refused_and_nothing_is_created(self):
        self.prepare()
        backend = self.start_session()
        self.status_before = self.repo_state(self.source)["status"]
        for state, working, screen, text in (("running", 0, IDLE_SCREEN, "working"), ("idle", 2, IDLE_SCREEN, "working"),
                                             ("idle", 0, DRAFT_SCREEN, "not sent"), ("idle", 0, BUSY_SCREEN, "working"),
                                             ("idle", 0, None, "could not read")):
            self.state, self.working, self.screen = state, working, screen
            status, body = await self.pack(backend)
            self.assertEqual(status, 409, body)
            self.assertIn(text, body)
        self.assertEqual(list(self.source_host.moves.root.glob("*")), [])
        self.assertEqual(self.repo_state(self.source)["status"], self.status_before)

    async def test_a_pending_approval_blocks_the_move(self):
        self.prepare()
        backend = self.start_session()
        resolve = Tmux.resolve

        async def with_approval(tmux, *args, **options):
            return replace(await resolve(tmux, *args, **options), pending_approval={"id": "x"})

        with patch.object(Tmux, "resolve", with_approval):
            status, body = await self.pack(backend)
        self.assertEqual((status, "permission" in body), (409, True))

    async def test_a_viewer_and_a_foreign_controller_are_refused_on_both_hosts(self):
        self.prepare()
        backend = self.start_session()
        session = await self.session(backend)
        body = {"socket": "default", "id": session.id, "generation": session.generation}
        status, _ = await self.post(self.source_client, "/v1/session-move/pack", body, headers={"Authorization": f"Bearer {'b' * 32}"})
        self.assertEqual(status, 403)
        status, _ = await self.post(self.target_client, "/v1/session-move/inspect", {}, headers={"Authorization": f"Bearer {'b' * 32}"})
        self.assertEqual(status, 403)
        status, _ = await self.post(self.target_client, f"/v1/session-move/{uuid4().hex}/unpack",
                                    {"folder": str(self.target)}, headers={"Authorization": f"Bearer {'b' * 32}"})
        self.assertEqual(status, 403)
        status, _ = await self.post(self.source_client, "/v1/session-move/pack", body, headers={"Authorization": "Bearer nope"})
        self.assertEqual(status, 401)

    async def test_a_submodule_is_refused_by_the_source(self):
        self.prepare()
        git(self.source, "-c", "protocol.file.allow=always", "submodule", "add", "-q", str(self.origin), "vendor")
        backend = self.start_session()
        status, body = await self.pack(backend)
        self.assertEqual((status, "submodules" in body), (409, True))
        self.assertEqual(list(self.source_host.moves.root.glob("*")), [])

    async def test_a_repository_that_is_not_on_the_target_is_reported_and_start_refuses_a_wrong_folder(self):
        self.prepare()
        backend = self.start_session()
        shutil.rmtree(self.target)
        wrong = self.target_home / "Repositories" / "wrong"
        subprocess.run(["git", "init", "-q", str(wrong)], check=True)
        packed, inspected, (status, body) = await self.relay(backend, folder=str(wrong))
        self.assertEqual(inspected["candidates"], [])
        self.assertEqual(status, 409)
        self.assertIn("not a clone", body)
        status, body = await self.post(self.target_client, "/v1/session-move/inspect",
                                       {"manifest": packed["manifest"], "folder": str(wrong)})
        self.assertEqual((status, body), (409, "That folder is a different repository."))
        status, body = await self.post(self.target_client, "/v1/session-move/inspect",
                                       {"manifest": packed["manifest"], "folder": str(self.root)})
        self.assertEqual(status, 409)
        self.assertEqual((self.launched, self.alive()), ([], [backend]))
        self.assertFalse((self.target_home / ".claude" / "projects").exists())

    async def test_the_client_can_choose_the_folder_when_none_is_found(self):
        self.prepare()
        backend = self.start_session()
        moved = self.root / "elsewhere" / "app-clone"
        moved.parent.mkdir()
        shutil.move(str(self.target), str(moved))
        packed, inspected, (status, started) = await self.relay(backend, folder=str(moved))
        self.assertEqual(inspected["candidates"], [])
        self.assertEqual(status, 200, started)
        status, found = await self.post(self.target_client, "/v1/session-move/inspect",
                                        {"manifest": packed["manifest"], "folder": str(moved)})
        self.assertEqual((status, [item["path"] for item in found["candidates"]]), (200, [str(moved)]))

    async def test_a_failed_launch_removes_the_worktree_and_conversation_and_loses_nothing(self):
        self.prepare()
        backend = self.start_session()
        before, target_before = self.repo_state(self.source), self.repo_state(self.target)
        self.fail_launch = True
        packed, _, (status, body) = await self.relay(backend)
        self.assertEqual(status, 409, body)
        self.assertEqual(self.repo_state(self.source), before)
        self.assertEqual(self.repo_state(self.target), target_before)
        self.assertEqual(git(self.target, "worktree", "list", "--porcelain").count("worktree "), 1)
        self.assertEqual(list((self.target_home / ".claude").rglob("*.jsonl")), [])
        self.assertEqual(self.alive(), [backend])
        # The package still sits on the target, so the same transfer can be tried again, or abandoned.
        self.fail_launch = False
        route = f"/v1/session-move/{packed['transfer']}"
        status, _ = await self.post(self.target_client, route + "/unpack", {"folder": str(self.target), "account": ".claude"})
        self.assertEqual(status, 200)
        status, started = await self.post(self.target_client, route + "/start", {"request_id": uuid4().hex})
        self.assertEqual(status, 200, started)

    async def test_cancelling_after_unpacking_removes_what_unpacking_made(self):
        self.prepare()
        backend = self.start_session()
        before, target_before = self.repo_state(self.source), self.repo_state(self.target)
        status, packed = await self.pack(backend)
        data = self.source_host.moves.transfers[packed["transfer"]].package.read_bytes()
        async with self.target_client.put(f"/v1/session-move/{packed['transfer']}/package", data=data,
                                          headers={**self.token, "X-Package-SHA256": packed["sha256"]}) as response:
            self.assertEqual(response.status, 200)
        route = f"/v1/session-move/{packed['transfer']}"
        status, body = await self.post(self.target_client, route + "/start", {"request_id": uuid4().hex})
        self.assertEqual((status, "Unpack" in body), (409, True))
        status, summary = await self.post(self.target_client, route + "/unpack", {"folder": str(self.target), "account": ".claude"})
        self.assertEqual(status, 200)
        self.assertTrue(Path(summary["path"]).is_dir())
        self.assertEqual(len(list((self.target_home / ".claude").rglob("*.jsonl"))), 1)
        await self.post(self.target_client, route + "/abort")
        await self.post(self.source_client, route + "/abort")
        self.assertFalse(Path(summary["path"]).exists())
        self.assertEqual(self.repo_state(self.target), target_before)
        self.assertEqual(list((self.target_home / ".claude").rglob("*.jsonl")), [])
        self.assertEqual((self.repo_state(self.source), self.launched, self.alive()), (before, [], [backend]))
        self.assertEqual(list(self.source_host.moves.root.glob("*")) + list(self.target_host.moves.root.glob("*")), [])

    async def test_the_same_request_id_starts_one_session(self):
        self.prepare()
        backend = self.start_session()
        packed, _, (status, first) = await self.relay(backend)
        self.assertEqual(status, 200)
        request_id = next(iter(self.target_host.new_sessions.db.execute("SELECT id FROM new_sessions")))[0]
        route = f"/v1/session-move/{packed['transfer']}"
        self.assertEqual(await self.post(self.target_client, route + "/start", {"request_id": request_id}), (200, first))
        self.assertEqual((await self.post(self.target_client, route + "/start", {"request_id": uuid4().hex}))[0], 409)
        self.assertEqual(len(self.launched), 1)

    async def test_abort_removes_the_packages_and_other_devices_cannot_use_a_transfer(self):
        self.prepare()
        backend = self.start_session()
        status, packed = await self.pack(backend)
        self.assertEqual(status, 200)
        self.assertTrue((self.source_host.moves.root / packed["transfer"] / "package.tar").is_file())
        async with self.source_client.get(f"/v1/session-move/{packed['transfer']}/package",
                                          headers={"Authorization": "Bearer " + "c" * 32}) as response:
            self.assertEqual(response.status, 401)
        await self.post(self.source_client, f"/v1/session-move/{packed['transfer']}/abort")
        self.assertFalse((self.source_host.moves.root / packed["transfer"]).exists())
        async with self.source_client.get(f"/v1/session-move/{packed['transfer']}/package", headers=self.token) as response:
            self.assertEqual(response.status, 404)

    async def test_a_damaged_upload_is_refused(self):
        self.prepare()
        backend = self.start_session()
        status, packed = await self.pack(backend)
        async with self.target_client.put(f"/v1/session-move/{packed['transfer']}/package", data=b"not the package",
                                          headers={**self.token, "X-Package-SHA256": packed["sha256"]}) as response:
            self.assertEqual(response.status, 409)
        self.assertEqual(list(self.target_host.moves.root.glob("*")), [])
        async with self.target_client.put(f"/v1/session-move/{packed['transfer']}/package", data=b"x", headers=self.token) as response:
            self.assertEqual(response.status, 400)

    async def test_the_account_must_be_one_the_target_has(self):
        self.prepare()
        backend = self.start_session()
        status, packed = await self.pack(backend)
        data = open(self.source_host.moves.transfers[packed["transfer"]].package, "rb").read()
        async with self.target_client.put(f"/v1/session-move/{packed['transfer']}/package", data=data,
                                          headers={**self.token, "X-Package-SHA256": packed["sha256"]}) as response:
            self.assertEqual(response.status, 200)
        # A hostile or unknown account name never reaches a path.
        for account in ("../.claude", ".claude-nobody", 3):
            status, body = await self.post(self.target_client, f"/v1/session-move/{packed['transfer']}/unpack",
                                           {"folder": str(self.target), "account": account})
            self.assertEqual(status, 409 if isinstance(account, str) else 409, body)
        self.assertEqual((self.launched, list((self.target_home / ".claude").rglob("*.jsonl"))), ([], []))
        # Another signed-in account with a different name is the user's choice.
        (self.target_home / ".claude-work").mkdir()
        (self.target_home / ".claude-work" / ".claude.json").write_text(json.dumps({"oauthAccount": {"organizationName": "Work"}}))
        route = f"/v1/session-move/{packed['transfer']}"
        status, unpacked = await self.post(self.target_client, route + "/unpack",
                                           {"folder": str(self.target), "account": ".claude-work"})
        self.assertEqual(status, 200, unpacked)
        status, started = await self.post(self.target_client, route + "/start", {"request_id": uuid4().hex})
        self.assertEqual(status, 200, started)
        self.assertIn("CLAUDE_CONFIG_DIR=" + str(self.target_home / ".claude-work"), self.launched[0]["command"][4])

    async def test_a_moved_codex_session_resumes_with_its_model_and_permissions_under_the_chosen_account(self):
        script(self.bin / "codex", "exit 0\n")
        worktree = self.target_home / "Repositories" / "_worktrees" / "app" / "x"
        worktree.mkdir(parents=True)
        record = json.dumps({"tool": "codex", "model": "gpt-5.1-codex", "permissions": "ask", "account": ".codex"})
        sessions = self.target_host.new_sessions
        started = await sessions.request(self.mac, {"request_id": uuid4().hex, "project": "@home", "title": "Codex job"},
                                         continuation={"folder": str(worktree), "agent": record, "session": THREAD,
                                                       "account": ".codex", "tool": "codex",
                                                       "worktree": json.dumps({"path": str(worktree), "branch": "x"})})
        self.assertEqual(started["state"], "created")
        command = self.launched[0]["command"]
        self.assertEqual(command[:3], ["/bin/sh", "-c", new_sessions.CODEX_MOVE_SCRIPT])
        self.assertEqual((command[5], command[7], command[8]), (str(self.target_home / ".codex"), THREAD, "/bin/zsh"))
        self.assertEqual(command[9:], ["--model", "gpt-5.1-codex", "--sandbox", "workspace-write", "--ask-for-approval", "on-request"])
        self.assertEqual(sessions.recorded_worktree(f"gitkittie-{next(iter(sessions.db.execute('SELECT id FROM new_sessions')))[0]}")["branch"], "x")
        row = sessions.db.execute("SELECT codex_thread, codex_home, launch_directory FROM new_sessions").fetchone()
        self.assertEqual(row, (THREAD, str(self.target_home / ".codex"), str(worktree)))
        # The script runs the resume subcommand with the extra words appended.
        done = subprocess.run(["/bin/sh", "-c", new_sessions.CODEX_MOVE_SCRIPT, "x", "/usr/bin:/bin", "/tmp", "/bin/echo", THREAD,
                               "/usr/bin/true", "--model", "m"], capture_output=True, text=True)
        self.assertEqual(done.stdout.strip(), f"resume {THREAD} --no-alt-screen --model m")


if __name__ == "__main__":
    unittest.main()
