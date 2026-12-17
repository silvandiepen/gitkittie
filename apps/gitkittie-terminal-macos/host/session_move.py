"""Move an idle agent session, with its work in progress, from one host to another.

Two halves run on two different hosts and never talk to each other: the client relays the package between them
over the connections it already has (see `session_move_host.py` for the routes).

* The source host `pack`s: the branch with its commits as a git bundle, the work in progress (staged, unstaged and
  untracked files) as two throw-away commits inside that same bundle, the agent's transcript, and the launch
  choices (agent, model, permission level, account folder name, never a credential). Packing only ever adds
  unreferenced objects to the repository's object store: no branch, index or file of the user's working tree is
  touched, and the temporary refs the bundle needs are removed again. The source session keeps running.
* The target host `restore`s: it fetches the bundle into a local clone of the same repository, creates a new
  worktree on a new branch at the moved commit, applies the work in progress on top, and checks that the result
  is byte for byte what the source had. Any failure removes exactly what was created and nothing else.

Functions are blocking and meant for `asyncio.to_thread`.
"""

import hashlib
import io
import json
import os
import re
import shutil
import tarfile
import tempfile
import time
from pathlib import Path

import agent_launch
import agent_mode
import conversations
import session_git
from session_git import run, text

VERSION = 1
MAX_PACKAGE = 128 * 1024 * 1024
MAX_TRANSCRIPT = 64 * 1024 * 1024
MAX_TRANSCRIPT_FILES = 400
MAX_MANIFEST = 64 * 1024
MAX_SCAN_DIRECTORIES = 600
SCAN_DEPTH = 3
# Where repositories usually live under the home folder, searched (to a shallow depth) for a clone of the repository.
REPOSITORY_FOLDERS = ("Repositories", "Developer", "Code", "src", "Projects", "git", "dev", "work")
SKIPPED_FOLDERS = {"node_modules", "Library", "Applications", ".Trash", "venv", ".venv", "_worktrees", "build", "dist"}
SHA = re.compile(r"[0-9a-f]{40}")
SHA256 = re.compile(r"[0-9a-f]{64}")
MOVE_ID = re.compile(r"[0-9a-f]{32}")
TRANSCRIPT_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,200}(?:/[A-Za-z0-9][A-Za-z0-9._-]{0,200}){0,6}")
ROLLOUT = re.compile(r"rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})\.jsonl")
ROLLOUT_FOLDER = re.compile(r"\d{4}/\d{2}/\d{2}")
ACCOUNT = re.compile(r"\.[A-Za-z0-9]+(?:-[A-Za-z0-9._-]+)?")
IN_PROGRESS = ("MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "BISECT_LOG")
IDENTITY = {"GIT_AUTHOR_NAME": "GitKittie Terminal", "GIT_AUTHOR_EMAIL": "terminal@gitkittie.invalid",
            "GIT_COMMITTER_NAME": "GitKittie Terminal", "GIT_COMMITTER_EMAIL": "terminal@gitkittie.invalid"}
NO_SIGNING = ("-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false")


class Refused(Exception):
    """A move that cannot or must not happen, with a message fit to show (it is short: clients show 300 characters)."""

    def __init__(self, message):
        super().__init__(message)
        self.message = message[:280]


# ---- Is the session ready to move? --------------------------------------------------------------------

def idle_problem(agent, state, subagents_working, pending_approval, screen, busy_by_process=False):
    """Why this agent cannot be moved right now, or None when it is idle at an empty prompt.

    The state the host already tracks must say idle, no permission request or subagent may be open, and the
    agent's own screen must show an empty prompt: a draft in the prompt, or a screen the host cannot read, is
    refused rather than guessed."""
    if pending_approval:
        return "The agent is waiting for a permission answer. Answer it first."
    if state in ("running", "needs-attention") or subagents_working or busy_by_process:
        return "The agent is working. Wait until it is idle."
    if state == "waiting-for-input":
        return "The agent is waiting for an answer. Answer it first."
    if screen is None:
        return "The host could not read the agent's screen to confirm it is idle."
    if agent == "claude":
        view = agent_mode.claude_view(screen)
        if view is None:
            return "The agent's prompt is not showing, so the host cannot tell it is idle."
        if view.running:
            return "The agent is working. Wait until it is idle."
        if not view.prompt_empty:
            return "The prompt has text that was not sent. Send or clear it first."
        return None
    view = agent_mode.codex_view(screen)
    if view is None:
        return "The agent's prompt is not showing, so the host cannot tell it is idle."
    if not view.idle:
        return "The agent is working, or its prompt has text that was not sent."
    return None


# ---- Refusals about the repository --------------------------------------------------------------------

def preflight(folder, path=None):
    """The repository around `folder`, or a Refused naming what makes it unfit to move."""
    repo = session_git.repo_of(folder, path)
    if repo is None:
        raise Refused("This session is not in a git repository.")
    if repo.head is None:
        raise Refused("The repository has no commits yet, so there is nothing to move.")
    git_dir = Path(text(run(repo.root, "rev-parse", "--absolute-git-dir", path=path)[1]))
    if any((git_dir / marker).exists() for marker in IN_PROGRESS):
        raise Refused("A merge, rebase or similar git operation is in progress. Finish or abort it first.")
    if run(repo.root, "ls-files", "-u", "-z", path=path)[1]:
        raise Refused("Some files have merge conflicts. Resolve them first.")
    _, entries, _ = run(repo.root, "ls-files", "-s", "-z", path=path, timeout=120)
    if (repo.root / ".gitmodules").exists() or any(entry.startswith(b"160000 ") for entry in entries.split(b"\x00")):
        raise Refused("This repository uses submodules. Moving sessions with submodules is not supported.")
    if uses_lfs(repo, path):
        raise Refused("This repository uses Git LFS. Moving sessions with LFS files is not supported.")
    return repo


def uses_lfs(repo, path=None):
    if (Path(repo.common) / "lfs").exists() or (repo.root / ".lfsconfig").exists():
        return True
    _, listing, _ = run(repo.root, "ls-files", "-z", "--", ".gitattributes", ":(glob)**/.gitattributes", path=path)
    for name in [item for item in listing.split(b"\x00") if item][:50]:
        try:
            with open(repo.root / name.decode("utf-8", errors="replace"), "rb") as handle:
                if b"filter=lfs" in handle.read(1024 * 1024):
                    return True
        except OSError:
            continue
    return False


# ---- Remote identity ----------------------------------------------------------------------------------

def normalize_remote(url):
    """One comparable form of a remote address: ssh, scp-style and https forms of one repository are equal."""
    if not url or not isinstance(url, str):
        return None
    form = session_git.https_form(url)
    value = form["https_url"] or url
    value = re.sub(r"^https?://", "", value.strip()).rstrip("/")
    return value.removesuffix(".git").lower() or None


def remote_urls(root, path=None):
    code, out, _ = run(root, "config", "--get-regexp", r"^remote\..*\.url$", path=path, check=False)
    found = []
    for line in text(out).splitlines() if code == 0 else []:
        _, _, value = line.partition(" ")
        normal = normalize_remote(session_git.redact_url(value))
        if normal and normal not in found:
            found.append(normal)
    return found


def root_commits(root, path=None):
    code, out, _ = run(root, "rev-list", "--max-parents=0", "--all", path=path, check=False, timeout=60)
    return text(out).split()[:8] if code == 0 else []


def same_repository(root, wanted, path=None):
    """Whether the clone at `root` is the repository described by `wanted` (its normalized remote and root commits)."""
    if wanted.get("remote"):
        return wanted["remote"] in remote_urls(root, path)
    return bool(set(wanted.get("roots") or []) & set(root_commits(root, path)))


def has_commit(root, sha, path=None):
    return bool(sha) and SHA.fullmatch(sha) is not None and \
        run(root, "cat-file", "-e", f"{sha}^{{commit}}", path=path, check=False)[0] == 0


# ---- Packing (source host) ----------------------------------------------------------------------------

def choose_base(repo, recorded_base, recorded_base_branch, path=None):
    """The commit the bundle is cut from: the newest ancestor of HEAD that the target most likely has already."""
    root = repo.root
    candidates = []

    def merge_base(reference):
        code, out, _ = run(root, "merge-base", "HEAD", reference, path=path, check=False)
        return text(out) if code == 0 else None

    code, upstream, _ = run(root, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}", path=path, check=False)
    if code == 0 and text(upstream):
        candidates.append(merge_base(text(upstream)))
    default = session_git.default_branch(root, path)
    remote = session_git.remote_of(root, path)
    for name in {recorded_base_branch, default} - {None}:
        if remote:
            candidates.append(merge_base(f"refs/remotes/{remote['name']}/{name}"))
    candidates.append(recorded_base)
    for name in (recorded_base_branch, default):
        if name:
            candidates.append(merge_base(f"refs/heads/{name}"))
    for candidate in candidates:
        if candidate and SHA.fullmatch(candidate) and has_commit(root, candidate, path) and \
                run(root, "merge-base", "--is-ancestor", candidate, repo.head, path=path, check=False)[0] == 0:
            return candidate
    return None


def snapshot(repo, move_id, path=None):
    """Capture the work in progress as two commits on top of HEAD, without touching the index or the working tree.

    `staged` has the tree of the real index; `work` has everything in the working tree that git would add with
    `git add -A` (tracked changes, untracked files, deletions; ignored files stay out). Returns (staged, work),
    both equal to HEAD when there is nothing to carry."""
    root = repo.root
    _, tree, _ = run(root, "write-tree", path=path)
    staged_tree = text(tree)
    git_index = Path(text(run(root, "rev-parse", "--path-format=absolute", "--git-path", "index", path=path)[1]))
    with tempfile.TemporaryDirectory(prefix="gkt-move-index-") as scratch:
        index = Path(scratch) / "index"
        if git_index.exists():
            shutil.copyfile(git_index, index)
        run(root, "add", "-A", path=path, extra={"GIT_INDEX_FILE": str(index)}, timeout=300,
            error="Git could not read the working tree.")
        work_tree = text(run(root, "write-tree", path=path, extra={"GIT_INDEX_FILE": str(index)})[1])
    head_tree = text(run(root, "rev-parse", f"{repo.head}^{{tree}}", path=path)[1])
    staged = work = repo.head
    if staged_tree != head_tree or work_tree != staged_tree:
        staged = text(run(root, "commit-tree", staged_tree, "-p", repo.head, "-m", f"Terminal move {move_id}: index",
                          path=path, extra=IDENTITY, prefix=NO_SIGNING)[1])
    if work_tree != staged_tree:
        work = text(run(root, "commit-tree", work_tree, "-p", staged, "-m", f"Terminal move {move_id}: working tree",
                        path=path, extra=IDENTITY, prefix=NO_SIGNING)[1])
    else:
        work = staged
    return staged, work


def pack(folder, *, move_id, staging, session, transcripts, source_name, full=False, recorded=None, path=None):
    """Build the package for the session whose agent runs in `folder`. Returns {manifest, size, sha256, file}.

    `session` is the launch description (tool, id, name, model, permissions, account); `transcripts` is a list of
    (name inside the package, source file). Raises Refused with a message for anything that must not be moved."""
    if not MOVE_ID.fullmatch(move_id):
        raise Refused("Invalid transfer.")
    repo = preflight(folder, path)
    folder = Path(folder).resolve()
    subdir = folder.relative_to(repo.root).as_posix() if folder.is_relative_to(repo.root) else "."
    base = None if full else choose_base(repo, (recorded or {}).get("base"), (recorded or {}).get("base_branch"), path)
    files, truncated = session_git.changes(repo.root, path)
    counts = {area: len({item["path"] for item in files if item["area"] == area}) for area in ("staged", "unstaged", "untracked")}
    if truncated:
        raise Refused("There are too many changed files (over 500) to move. Commit some of them first.")
    prefix = f"refs/gitkittie/move/{move_id}"
    refs = [f"{prefix}/head"]
    staging = Path(staging)
    staging.mkdir(parents=True, exist_ok=True)
    bundle = staging / "repo.bundle"
    try:
        staged, work = snapshot(repo, move_id, path)
        run(repo.root, "update-ref", refs[0], repo.head, path=path)
        if work != repo.head:
            refs.append(f"{prefix}/wip")
            run(repo.root, "update-ref", refs[1], work, path=path)
        exclusion = [f"^{base}"] if base else []
        _, count, _ = run(repo.root, "rev-list", "--count", *refs, *exclusion, path=path, timeout=120)
        has_bundle = int(text(count) or 0) > 0
        if has_bundle:
            code, _, detail = run(repo.root, "bundle", "create", str(bundle), *refs, *exclusion, path=path, timeout=600,
                                  check=False)
            if code:
                raise Refused(f"Git could not pack the branch. {session_git.tail(detail, 3)}")
    finally:
        for ref in refs:
            run(repo.root, "update-ref", "-d", ref, path=path, check=False)
    bundle_size = bundle.stat().st_size if has_bundle else 0
    if bundle_size > MAX_PACKAGE:
        raise Refused(f"The branch and its changes are {bundle_size // 1048576} MB, over the {MAX_PACKAGE // 1048576} MB limit.")
    entries, total = [], 0
    for name, source in transcripts:
        size = Path(source).stat().st_size
        total += size
        entries.append({"name": name, "size": size})
    if total > MAX_TRANSCRIPT or len(entries) > MAX_TRANSCRIPT_FILES:
        raise Refused(f"The conversation is {total // 1048576} MB, over the {MAX_TRANSCRIPT // 1048576} MB limit.")
    remote = session_git.remote_of(repo.root, path)
    manifest = {
        "version": VERSION, "id": move_id, "created_at": int(time.time()), "source": source_name[:80],
        "session": session,
        "repo": {"name": repo.name, "remote": normalize_remote(remote["url"]) if remote else None,
                 "roots": root_commits(repo.root, path), "branch": repo.branch, "head": repo.head, "base": base,
                 "base_branch": (recorded or {}).get("base_branch"), "subdir": subdir,
                 "unpushed": session_git.count_unpushed(repo.root, None, path)},
        "wip": {"staged_commit": staged if staged != repo.head else None, "work_commit": work if work != repo.head else None,
                **counts},
        "bundle": has_bundle, "transcripts": entries}
    package = staging / "package.tar"
    with tarfile.open(package, "w") as archive:
        data = json.dumps(manifest, sort_keys=True).encode()
        info = tarfile.TarInfo("manifest.json")
        info.size = len(data)
        archive.addfile(info, io.BytesIO(data))
        if has_bundle:
            archive.add(bundle, arcname="repo.bundle", recursive=False)
        for name, source in transcripts:
            archive.add(source, arcname=f"transcript/{name}", recursive=False)
    bundle.unlink(missing_ok=True)
    size = package.stat().st_size
    if size > MAX_PACKAGE:
        package.unlink(missing_ok=True)
        raise Refused(f"The package is {size // 1048576} MB, over the {MAX_PACKAGE // 1048576} MB limit.")
    return {"manifest": manifest, "size": size, "sha256": file_digest(package), "file": package}


def file_digest(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def claude_files(source, session_id):
    """The Claude Code conversation file and the regular files in its sibling folder (subagents, large tool results)."""
    source = Path(source)
    found = [(f"{session_id}.jsonl", source)]
    extra = source.parent / session_id
    if extra.is_dir() and not extra.is_symlink():
        for entry in sorted(extra.rglob("*")):
            relative = entry.relative_to(extra).as_posix()
            if (entry.is_file() and not entry.is_symlink() and TRANSCRIPT_NAME.fullmatch(f"{session_id}/{relative}")
                    and ".." not in relative.split("/")):
                found.append((f"{session_id}/{relative}", entry))
    return found


def codex_identity(path, home):
    """(thread id, account folder name, dated folder) of a located Codex rollout file, or None."""
    try:
        resolved = Path(path).resolve(strict=True)
        match = ROLLOUT.fullmatch(resolved.name)
        if match is None or conversations.accept(resolved, "codex", home) is None:
            return None
        dated = "/".join(resolved.parents[index].name for index in (2, 1, 0))
        if not ROLLOUT_FOLDER.fullmatch(dated) or resolved.parents[3].name != "sessions":
            return None
        for folder in agent_launch.account_folders(agent_launch.AGENTS["codex"], home):
            if folder.resolve() == resolved.parents[4]:
                return match[1], folder.name, dated
    except (OSError, RuntimeError, ValueError, IndexError):
        return None
    return None


# ---- Reading a package (target host) ------------------------------------------------------------------

def check_manifest(manifest):
    """Validate a manifest strictly. Everything a later step uses has been type- and shape-checked here."""
    def fail():
        raise Refused("This package is not valid.")

    if not isinstance(manifest, dict) or manifest.get("version") != VERSION or not MOVE_ID.fullmatch(str(manifest.get("id"))):
        fail()
    session, repo, wip = manifest.get("session"), manifest.get("repo"), manifest.get("wip")
    if not isinstance(session, dict) or not isinstance(repo, dict) or not isinstance(wip, dict):
        fail()
    tool = session.get("tool")
    if tool not in agent_launch.AGENTS:
        fail()
    agent = agent_launch.AGENTS[tool]
    name = session.get("name")
    if not isinstance(name, str) or not name.strip() or len(name) > 80 or not name.isprintable():
        fail()
    identity = session.get("id")
    if not isinstance(identity, str) or not (agent_launch.CLAUDE_SESSION if tool == "claude" else conversations.THREAD).fullmatch(identity):
        fail()
    if session.get("model") is not None and not (isinstance(session["model"], str) and agent_launch.MODEL.fullmatch(session["model"])):
        fail()
    if session.get("permissions") is not None and session["permissions"] not in agent.permissions:
        fail()
    if not isinstance(session.get("account"), str) or not ACCOUNT.fullmatch(session["account"]) \
            or not session["account"].startswith(agent.account_folder):
        fail()
    if not isinstance(repo.get("head"), str) or not SHA.fullmatch(repo["head"]):
        fail()
    for key in ("base",):
        if repo.get(key) is not None and not (isinstance(repo[key], str) and SHA.fullmatch(repo[key])):
            fail()
    for key in ("branch", "base_branch", "remote", "name"):
        if repo.get(key) is not None and not (isinstance(repo[key], str) and len(repo[key]) <= 300 and repo[key].isprintable()):
            fail()
    if not isinstance(repo.get("roots"), list) or not all(isinstance(item, str) and SHA.fullmatch(item) for item in repo["roots"]):
        fail()
    subdir = repo.get("subdir", ".")
    if not isinstance(subdir, str) or len(subdir) > 500 or subdir.startswith("/") or ".." in subdir.split("/") \
            or "\x00" in subdir:
        fail()
    for key in ("staged_commit", "work_commit"):
        if wip.get(key) is not None and not (isinstance(wip[key], str) and SHA.fullmatch(wip[key])):
            fail()
    if wip.get("work_commit") is not None and wip.get("staged_commit") is None:
        fail()
    transcripts = manifest.get("transcripts")
    if not isinstance(transcripts, list) or not transcripts or len(transcripts) > MAX_TRANSCRIPT_FILES:
        fail()
    names = []
    for entry in transcripts:
        if not isinstance(entry, dict) or not isinstance(entry.get("name"), str) or not isinstance(entry.get("size"), int) \
                or entry["size"] < 0 or not TRANSCRIPT_NAME.fullmatch(entry["name"]) or ".." in entry["name"].split("/"):
            fail()
        names.append(entry["name"])
    if tool == "claude":
        if f"{identity}.jsonl" not in names or any(name != f"{identity}.jsonl" and not name.startswith(f"{identity}/")
                                                    for name in names):
            fail()
    else:
        rollout = ROLLOUT.fullmatch(names[0]) if len(names) == 1 else None
        if rollout is None or rollout[1].lower() != identity.lower() \
                or not isinstance(session.get("dated"), str) or not ROLLOUT_FOLDER.fullmatch(session["dated"]):
            fail()
    if sum(entry["size"] for entry in transcripts) > MAX_TRANSCRIPT or not isinstance(manifest.get("bundle"), bool):
        fail()
    return manifest


def unpack(package, destination):
    """Extract a package into `destination` with strict checks. Only the expected regular files are written."""
    destination = Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    total = 0
    try:
        with tarfile.open(package, "r") as archive:
            for member in archive:
                name = member.name
                allowed = name in ("manifest.json", "repo.bundle") or (
                    name.startswith("transcript/") and TRANSCRIPT_NAME.fullmatch(name[11:]) is not None
                    and ".." not in name.split("/"))
                if not allowed or not member.isreg() or member.size < 0:
                    raise Refused("This package has an unexpected entry and was not opened.")
                total += member.size
                if total > MAX_PACKAGE or (name == "manifest.json" and member.size > MAX_MANIFEST):
                    raise Refused("This package is larger than allowed and was not opened.")
                target = destination / name
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(member) as source, open(target, "wb") as sink:
                    shutil.copyfileobj(source, sink)
    except (tarfile.TarError, OSError, EOFError) as error:
        raise Refused("This package could not be read.") from error
    try:
        manifest = json.loads((destination / "manifest.json").read_text())
    except (OSError, ValueError, RecursionError):
        raise Refused("This package has no readable manifest.") from None
    check_manifest(manifest)
    expected = {f"transcript/{entry['name']}": entry["size"] for entry in manifest["transcripts"]}
    found = {str(item.relative_to(destination).as_posix()): item.stat().st_size
             for item in destination.rglob("*") if item.is_file() and item.name not in ("manifest.json", "repo.bundle")}
    if found != expected or (destination / "repo.bundle").exists() != manifest["bundle"]:
        raise Refused("This package does not match its manifest.")
    return manifest


# ---- Finding the repository on the target -------------------------------------------------------------

def repository_root(folder, path=None):
    """The main checkout of the repository around `folder` (never a linked worktree), or None."""
    repo = session_git.repo_of(folder, path)
    if repo is None:
        return None
    return repo.common.parent if repo.common.name == ".git" else None


def find_repositories(wanted, *, hints=(), home, extra_roots=(), path=None):
    """Local clones of the described repository: from known folders first, then a shallow search of usual places."""
    found, seen_roots, budget = [], set(), [MAX_SCAN_DIRECTORIES]

    def consider(folder):
        root = repository_root(folder, path)
        if root is None or root in seen_roots:
            return
        seen_roots.add(root)
        if same_repository(root, wanted, path):
            found.append(root)

    for hint in hints:
        try:
            if Path(hint).is_dir():
                consider(hint)
        except OSError:
            continue

    def walk(folder, depth):
        if budget[0] <= 0:
            return
        budget[0] -= 1
        if (folder / ".git").exists():
            consider(folder)
            return
        if depth >= SCAN_DEPTH:
            return
        try:
            children = sorted((entry for entry in os.scandir(folder) if entry.is_dir(follow_symlinks=False)
                               and entry.name not in SKIPPED_FOLDERS and not entry.name.startswith(".")),
                              key=lambda entry: entry.name)
        except OSError:
            return
        for entry in children:
            walk(Path(entry.path), depth + 1)

    for name in REPOSITORY_FOLDERS:
        walk(Path(home) / name, 0)
    for root in extra_roots:
        walk(Path(root), 0)
    return found


def describe_repository(root, manifest, path=None):
    repo = session_git.repo_of(root, path)
    return {"path": str(root), "name": root.name, "branch": repo.branch if repo else None,
            "has_base": manifest["repo"]["base"] is None or has_commit(root, manifest["repo"]["base"], path)}


# ---- Restoring (target host) --------------------------------------------------------------------------

def branch_for(manifest, move_id):
    name = manifest["repo"].get("branch") or ""
    return name if name and session_git.check_branch(name) is None else f"{manifest['session']['tool']}/moved-{move_id[:8]}"


def free_branch(root, name, worktree_root, repo_name, path=None):
    """(branch, worktree path): the wanted branch name, or the first free `name-2`, `name-3`... when it is taken."""
    for number in range(1, 60):
        candidate = name if number == 1 else f"{name}-{number}"
        if session_git.check_branch(candidate):
            candidate = f"{name[:90]}-{number}"
        target = Path(worktree_root).resolve() / session_git.safe_part(repo_name) / candidate.replace("/", "-")
        taken = run(root, "show-ref", "--verify", "--quiet", f"refs/heads/{candidate}", path=path, check=False)[0] == 0
        if not taken and not target.exists():
            return candidate, target
    raise Refused("No free branch name was found on this host.")


def tree_of_working_directory(worktree, path=None):
    """The tree git would record for everything in the working tree (`add -A`), without touching its real index."""
    with tempfile.TemporaryDirectory(prefix="gkt-move-verify-") as scratch:
        index = Path(scratch) / "index"
        git_index = Path(text(run(worktree, "rev-parse", "--path-format=absolute", "--git-path", "index", path=path)[1]))
        if git_index.exists():
            shutil.copyfile(git_index, index)
        run(worktree, "add", "-A", path=path, extra={"GIT_INDEX_FILE": str(index)}, timeout=300)
        return text(run(worktree, "write-tree", path=path, extra={"GIT_INDEX_FILE": str(index)})[1])


def apply_work(worktree, manifest, path=None):
    """Recreate the source's index and working tree in a clean worktree at HEAD, then prove they match."""
    head, staged, work = manifest["repo"]["head"], manifest["wip"]["staged_commit"], manifest["wip"]["work_commit"]
    staged = staged or head
    work = work or staged
    if staged != head:
        _, patch, _ = run(worktree, "diff", "--binary", "--full-index", "--no-ext-diff", "--no-textconv", head, staged, path=path,
                          timeout=300)
        if patch:
            run(worktree, "apply", "--index", "--binary", "--whitespace=nowarn", path=path, input=patch, timeout=300,
                error="Git could not apply the staged changes.")
    if work != staged:
        _, patch, _ = run(worktree, "diff", "--binary", "--full-index", "--no-ext-diff", "--no-textconv", staged, work, path=path,
                          timeout=300)
        if patch:
            run(worktree, "apply", "--binary", "--whitespace=nowarn", path=path, input=patch, timeout=300,
                error="Git could not apply the unstaged changes.")
    expected_work = text(run(worktree, "rev-parse", f"{work}^{{tree}}", path=path)[1])
    expected_index = text(run(worktree, "rev-parse", f"{staged}^{{tree}}", path=path)[1])
    if text(run(worktree, "write-tree", path=path)[1]) != expected_index or \
            tree_of_working_directory(worktree, path) != expected_work:
        raise Refused("The changes did not come out identical on this host, so nothing was kept.")


class Restored:
    """What a restore created, so a failure later on can remove exactly that."""

    def __init__(self, root, move_id, path=None):
        self.root, self.move_id, self.path = Path(root), move_id, path
        self.worktree = self.branch = None
        self.files = []

    def undo(self):
        for file in reversed(self.files):
            try:
                Path(file).unlink(missing_ok=True)
            except OSError:
                pass
        for file in reversed(self.files):
            for parent in Path(file).parents:
                try:
                    if parent.name == "projects" or parent.name == "sessions":
                        break
                    parent.rmdir()
                except OSError:
                    break
        if self.worktree is not None:
            run(self.root, "worktree", "remove", "--force", str(self.worktree), path=self.path, check=False, timeout=120)
            shutil.rmtree(self.worktree, ignore_errors=True)
            run(self.root, "worktree", "prune", path=self.path, check=False)
        if self.branch:
            run(self.root, "branch", "-D", self.branch, path=self.path, check=False)
        self.drop_refs()

    def drop_refs(self):
        code, out, _ = run(self.root, "for-each-ref", "--format=%(refname)", f"refs/gitkittie/move/{self.move_id}/",
                           path=self.path, check=False)
        for ref in text(out).splitlines() if code == 0 else []:
            run(self.root, "update-ref", "-d", ref, path=self.path, check=False)


def restore_repository(root, staging, manifest, worktree_root, path=None):
    """Create the worktree with the commits and the work in progress. Returns a Restored (with .worktree, .branch)."""
    move_id, repo = manifest["id"], manifest["repo"]
    created = Restored(root, move_id, path)
    bundle = Path(staging) / "repo.bundle"
    try:
        if manifest["bundle"]:
            code, _, detail = run(root, "bundle", "verify", str(bundle), path=path, check=False, timeout=300)
            if code:
                raise Refused("This host's copy of the repository lacks commits the branch is built on. "
                              "Fetch the repository there first, or move the session again with its full history.")
            run(root, "fetch", "--quiet", "--no-tags", str(bundle),
                f"+refs/gitkittie/move/{move_id}/*:refs/gitkittie/move/{move_id}/*", path=path, timeout=600,
                error="Git could not read the package's branch.")
        if not has_commit(root, repo["head"], path):
            raise Refused("This host's copy of the repository lacks the session's commit. Fetch it there first.")
        branch, target = free_branch(root, branch_for(manifest, move_id), worktree_root, repo["name"] or root.name, path)
        try:
            target.parent.mkdir(parents=True, exist_ok=True)
        except OSError:
            raise Refused(f"This host could not create {target.parent}.") from None
        created.worktree, created.branch = target, branch
        run(root, "worktree", "add", "-b", branch, str(target), repo["head"], path=path, timeout=300,
            error="Git could not create the worktree.")
        created.worktree = target.resolve()
        apply_work(created.worktree, manifest, path)
        created.drop_refs()
        return created
    except BaseException:
        created.undo()
        raise


def place_transcript(manifest, staging, home, account, launch_folder):
    """Copy the conversation where the agent will look for it from `launch_folder`. Returns the files it created.

    Claude Code finds `<account>/projects/<slug of the folder>/<session>.jsonl`; Codex finds the rollout under
    `<account>/sessions/<date>/`. A file already there is replaced only when the package's is larger or newer."""
    tool = manifest["session"]["tool"]
    agent = agent_launch.AGENTS[tool]
    folders = {item.name: item for item in agent_launch.account_folders(agent, home)}
    if account not in folders:
        raise Refused("That account is unavailable on this host.")
    base = folders[account]
    if tool == "claude":
        destination = base / "projects" / conversations.project_slug(Path(launch_folder).resolve())
    else:
        destination = base / "sessions" / manifest["session"]["dated"]
    created = []
    try:
        for part in (base, *(base / Path(*destination.relative_to(base).parts[:count])
                             for count in range(1, len(destination.relative_to(base).parts) + 1))):
            if part.is_symlink():
                raise Refused("The conversation folder on this host is a link.")
        for entry in manifest["transcripts"]:
            source = Path(staging) / "transcript" / entry["name"]
            target = destination / entry["name"]
            if target.is_symlink():
                raise Refused("A conversation file on this host is a link.")
            target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            if target.exists():
                before, after = source.stat(), target.stat()
                if not (before.st_size > after.st_size or before.st_mtime > after.st_mtime):
                    continue
            handle, temporary = tempfile.mkstemp(dir=target.parent, prefix=".move-", suffix=".tmp")
            try:
                with os.fdopen(handle, "wb") as writer, open(source, "rb") as reader:
                    shutil.copyfileobj(reader, writer)
                os.chmod(temporary, 0o600)
                existed = target.exists()
                os.replace(temporary, target)
            except BaseException:
                Path(temporary).unlink(missing_ok=True)
                raise
            if not existed:
                created.append(target)
    except OSError as error:
        for file in created:
            file.unlink(missing_ok=True)
        raise Refused("The conversation could not be copied on this host.") from error
    except Refused:
        for file in created:
            file.unlink(missing_ok=True)
        raise
    main = destination / f"{manifest['session']['id']}.jsonl" if tool == "claude" else \
        destination / manifest["transcripts"][0]["name"]
    if conversations.accept(main, tool, home) is None:
        for file in created:
            file.unlink(missing_ok=True)
        raise Refused("The conversation could not be verified on this host.")
    return created
