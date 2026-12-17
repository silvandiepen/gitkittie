"""Local git operations for a session: its own worktree, the changes in it, commit, push and removal.

Everything here runs the host's own `git` against a folder on this host. Nothing here talks to a git
host's API: opening a pull request is GitPont's job on the client, and a push gets its credentials from
GitPont too (see `push`). Functions are blocking and meant for `asyncio.to_thread`.
"""

import os
import re
import subprocess
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

from aiohttp import web

DEFAULT_WORKTREE_ROOT = "Repositories/_worktrees"
BRANCH = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,99}")
MAX_FILES = 500
MAX_DIFF_LINES = 3000
MAX_DIFF_BYTES = 400 * 1024
MAX_COUNTED_BYTES = 1024 * 1024
MAX_COMMITS = 50
MAX_MESSAGE = 10_000
# What a pushing client may send: GitPont's own `-c credential.helper=…` pair and its environment.
CREDENTIAL_ENVIRONMENT = {"GITPONT_USERNAME", "GITPONT_TOKEN", "GIT_TERMINAL_PROMPT"}


# Variables that point git at a particular repository: a host started from a hook must not inherit them.
REPOSITORY_VARIABLES = {"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX",
                        "GIT_OBJECT_DIRECTORY", "GIT_NAMESPACE", "GIT_ALTERNATE_OBJECT_DIRECTORIES"}


def git_environment(path=None, extra=None):
    environment = {key: value for key, value in os.environ.items() if key not in REPOSITORY_VARIABLES}
    environment.update({"GIT_TERMINAL_PROMPT": "0", "GIT_EDITOR": "true", "LC_ALL": "C.UTF-8", "LANG": "C.UTF-8"})
    if path:
        environment["PATH"] = path
    environment.update(extra or {})
    return environment


def run(folder, *arguments, path=None, extra=None, prefix=(), timeout=30, check=True, error="Git could not do that.",
        input=None):
    """Run git in `folder`; return (status, stdout bytes, stderr text). With `check`, a failure is a 409.

    `input` (bytes) is written to git's standard input."""
    try:
        done = subprocess.run(["git", *prefix, "-C", str(folder), *arguments], capture_output=True,
                              **({"input": input} if input is not None else {"stdin": subprocess.DEVNULL}),
                              timeout=timeout, env=git_environment(path, extra))
    except FileNotFoundError:
        raise web.HTTPServiceUnavailable(text="Git is not installed on the host.") from None
    except subprocess.TimeoutExpired:
        raise web.HTTPServiceUnavailable(text="Git did not finish in time.") from None
    detail = done.stderr.decode("utf-8", errors="replace").strip()
    if check and done.returncode:
        raise web.HTTPConflict(text=f"{error} {tail(detail)}".strip())
    return done.returncode, done.stdout, detail


def tail(text, lines=12):
    return "\n".join(text.splitlines()[-lines:])[:2000]


def text(data):
    return data.decode("utf-8", errors="replace").strip()


# ---- Where a session is -------------------------------------------------------------------------------

def quick_branch(directory):
    """Branch of the repository around `directory` by reading HEAD directly, without starting git.

    Returns (branch or short commit, is_linked_worktree) or None outside a repository. Cheap enough to run for
    every session on every inventory."""
    try:
        current = Path(directory).resolve()
    except (OSError, RuntimeError, ValueError):
        return None
    for folder in (current, *list(current.parents)[:40]):
        marker = folder / ".git"
        try:
            if marker.is_dir():
                head, linked = marker / "HEAD", False
            elif marker.is_file():
                line = marker.read_text(errors="replace").strip()
                if not line.startswith("gitdir:"):
                    return None
                head, linked = (folder / line[7:].strip()) / "HEAD", True
            else:
                continue
            value = head.read_text(errors="replace").strip()
        except OSError:
            return None
        if value.startswith("ref: refs/heads/"):
            return value[16:], linked
        return (value[:7], linked) if value else None
    return None


@dataclass
class Repo:
    root: Path
    common: Path
    name: str
    branch: str | None
    head: str | None
    linked: bool


def repo_of(folder, path=None):
    """Describe the repository containing `folder`, or None when it is not inside one."""
    if not Path(folder).is_dir():
        return None
    code, out, _ = run(folder, "rev-parse", "--show-toplevel", "--path-format=absolute", "--git-common-dir", "--git-dir",
                       path=path, check=False)
    if code:
        return None
    lines = text(out).splitlines()
    if len(lines) != 3:
        return None
    root, common, gitdir = (Path(line) for line in lines)
    name = common.parent.name if common.name == ".git" else common.name.removesuffix(".git")
    code, branch, _ = run(root, "symbolic-ref", "--quiet", "--short", "HEAD", path=path, check=False)
    code, head, _ = run(root, "rev-parse", "--verify", "--quiet", "HEAD", path=path, check=False)
    return Repo(root, common, name, text(branch) or None, text(head) or None, gitdir.resolve() != common.resolve())


# ---- Worktrees ----------------------------------------------------------------------------------------

def check_branch(name):
    if not isinstance(name, str) or not BRANCH.fullmatch(name) or ".." in name or "//" in name or "@{" in name \
            or name.endswith(("/", ".", ".lock")) or "/." in name or name.startswith("-"):
        return "Use letters, numbers, dots, dashes, underscores and slashes (up to 100 characters) in the branch name."
    return None


def safe_part(name):
    return re.sub(r"[^A-Za-z0-9._-]+", "-", name).strip(".-") or "repo"


def effective_root(setting, home):
    return Path(setting).expanduser() if setting else Path(home) / DEFAULT_WORKTREE_ROOT


def check_root(value, home):
    """Validate a worktree location the user typed. Returns the cleaned setting ("" = default) or raises 400."""
    if value is None:
        return ""
    if not isinstance(value, str) or len(value) > 4096 or "\x00" in value or not value.isprintable():
        raise web.HTTPBadRequest(text="Enter a folder path for worktrees.")
    value = value.strip()
    if not value:
        return ""
    folder = Path(value).expanduser()
    if not folder.is_absolute():
        raise web.HTTPBadRequest(text="The worktree location must be an absolute path, or start with ~/.")
    folder = Path(os.path.normpath(folder))
    if folder == Path(folder.anchor) or folder == Path(home):
        raise web.HTTPBadRequest(text="Choose a dedicated folder for worktrees, not the home or root folder.")
    existing = folder
    while not existing.exists():
        existing = existing.parent
    if not existing.is_dir() or not os.access(existing, os.W_OK | os.X_OK):
        raise web.HTTPBadRequest(text="The host cannot create that folder.")
    return str(folder)


def remote_default(root, path=None):
    """(branch, ref) of the default branch of `origin` as last fetched, or None without a remote or such a branch."""
    code, out, _ = run(root, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD", path=path, check=False)
    candidates = [text(out).removeprefix("origin/")] if code == 0 and text(out) else []
    for name in (*candidates, "main", "master"):
        if run(root, "show-ref", "--verify", "--quiet", f"refs/remotes/origin/{name}", path=path, check=False)[0] == 0:
            return name, f"origin/{name}"
    return None


def plan_worktree(folder, branch, root, path=None, base=None):
    """Work out where a worktree for `folder`'s repository would go. Returns a dict; "error" explains a refusal.

    It starts from `base` (a branch, tag or commit) when one is given, else from the remote's default branch
    (`origin/main`) when the repository has one, else from the commit that is checked out."""
    repo = repo_of(folder, path)
    if repo is None:
        return {"repo": False, "error": "This folder is not inside a git repository."}
    plan = {"repo": True, "repo_name": repo.name, "repo_root": str(repo.root), "base_branch": repo.branch,
            "base": repo.head, "base_label": repo.branch or (repo.head[:7] if repo.head else None), "base_ref": None,
            "root": str(root), "branch": branch, "path": None, "error": None}
    if repo.head is None:
        plan["error"] = "This repository has no commits yet, so there is nothing to branch from."
        return plan
    if base is not None:
        if not isinstance(base, str) or not base.strip() or base.startswith("-") or len(base) > 200 or not base.isprintable():
            plan["error"] = "Choose a branch, tag or commit to start from."
            return plan
        base = base.strip()
        code, out, _ = run(repo.root, "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}", path=path, check=False)
        if code:
            plan["error"] = f"{base} is not a branch, tag or commit in this repository."
            return plan
        plan.update(base=text(out), base_label=base, base_branch=base.removeprefix("origin/"), base_ref=base)
    elif (default := remote_default(repo.root, path)):
        code, out, _ = run(repo.root, "rev-parse", f"refs/remotes/{default[1]}", path=path, check=False)
        plan.update(base=text(out), base_label=default[1], base_branch=default[0], base_ref=default[1])
    if branch:
        problem = check_branch(branch)
        if problem:
            plan["error"] = problem
            return plan
        target = Path(root).resolve() / safe_part(repo.name) / branch.replace("/", "-")
        plan["path"] = str(target)
        code, _, _ = run(repo.root, "show-ref", "--verify", "--quiet", f"refs/heads/{branch}", path=path, check=False)
        if code == 0:
            plan["error"] = f"A branch named {branch} already exists."
        elif target.exists():
            plan["error"] = f"{target} already exists on the host."
    return plan


def add_worktree(plan, path=None):
    """Create the worktree. A base on `origin` is fetched first, so the branch starts from the latest commit."""
    if plan["error"]:
        raise web.HTTPConflict(text=plan["error"])
    target = Path(plan["path"])
    if (plan.get("base_ref") or "").startswith("origin/"):
        run(plan["repo_root"], "fetch", "--quiet", "origin", path=path, timeout=120,
            error="Git could not fetch origin, so the worktree would not start from the latest commit.")
        code, out, _ = run(plan["repo_root"], "rev-parse", "--verify", "--quiet", f"{plan['base_ref']}^{{commit}}", path=path,
                           check=False)
        if code:
            raise web.HTTPConflict(text=f"{plan['base_ref']} no longer exists on origin.")
        plan["base"] = text(out)
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
    except OSError:
        raise web.HTTPConflict(text=f"The host could not create {target.parent}.") from None
    run(plan["repo_root"], "worktree", "add", "-b", plan["branch"], str(target), plan["base"], path=path, timeout=120,
        error="Git could not create the worktree.")
    return target.resolve()


# ---- Changes ------------------------------------------------------------------------------------------

def count_lines(file):
    """(additions, binary) for an untracked file; additions is None when the file is too large to count."""
    try:
        descriptor = os.open(file, os.O_RDONLY | os.O_NOFOLLOW)
    except OSError:
        return 0, False
    try:
        with os.fdopen(descriptor, "rb") as handle:
            data = handle.read(MAX_COUNTED_BYTES + 1)
    except OSError:
        return 0, False
    if b"\x00" in data[:8000]:
        return 0, True
    if len(data) > MAX_COUNTED_BYTES:
        return None, False
    return data.count(b"\n") + (1 if data and not data.endswith(b"\n") else 0), False


def numstat(folder, *arguments, path=None):
    """{path: (additions, deletions, binary)} from `git diff --numstat -z`."""
    _, out, _ = run(folder, "diff", "--numstat", "-z", "-M", "--no-ext-diff", *arguments, path=path)
    parts, counts, index = out.split(b"\x00"), {}, 0
    while index < len(parts) and parts[index]:
        added, removed, name = parts[index].decode("utf-8", errors="replace").split("\t", 2)
        if name == "":
            name = parts[index + 2].decode("utf-8", errors="replace")
            index += 2
        index += 1
        binary = added == "-"
        counts[name] = (0 if binary else int(added), 0 if binary else int(removed), binary)
    return counts


LABELS = {"M": "modified", "A": "added", "D": "deleted", "R": "renamed", "C": "copied", "T": "type changed",
          "U": "conflicted", "?": "untracked"}


def changes(folder, path=None):
    """Changed files as one entry per (file, area): staged, unstaged or untracked."""
    _, out, _ = run(folder, "status", "--porcelain=v1", "-z", "-uall", "--no-renames", path=path)
    root = Path(text(run(folder, "rev-parse", "--show-toplevel", path=path)[1]))
    staged_counts = numstat(folder, "--cached", path=path)
    unstaged_counts = numstat(folder, path=path)
    files, truncated = [], False
    for entry in out.split(b"\x00"):
        if len(entry) < 4:
            continue
        x, y, name = chr(entry[0]), chr(entry[1]), entry[3:].decode("utf-8", errors="replace")
        if len(files) >= MAX_FILES:
            truncated = True
            break
        if x == "?" and y == "?":
            added, binary = count_lines(root / name)
            files.append({"path": name, "area": "untracked", "status": "untracked", "additions": added,
                          "deletions": 0, "binary": binary})
            continue
        for area, letter, counts in (("staged", x, staged_counts), ("unstaged", y, unstaged_counts)):
            if letter in " ?":
                continue
            added, removed, binary = counts.get(name, (0, 0, False))
            files.append({"path": name, "area": area, "status": LABELS.get(letter, "modified"), "additions": added,
                          "deletions": removed, "binary": binary})
    order = {"staged": 0, "unstaged": 1, "untracked": 2}
    files.sort(key=lambda item: (order[item["area"]], item["path"]))
    return files, truncated


def parse_unified(data):
    """Turn one file's `git diff` output into hunks of numbered lines. Binary files have no hunks."""
    result = {"binary": False, "hunks": [], "truncated": False}
    hunk, old, new, lines, size = None, 0, 0, 0, 0
    for raw in data.decode("utf-8", errors="replace").split("\n"):
        if raw.startswith("Binary files ") or raw.startswith("GIT binary patch"):
            result["binary"] = True
            break
        if raw.startswith("@@"):
            match = re.match(r"@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@", raw)
            if not match:
                continue
            old, new = int(match[1]), int(match[2])
            hunk = {"header": raw, "lines": []}
            result["hunks"].append(hunk)
            continue
        if hunk is None or raw.startswith("\\"):
            continue
        kind = raw[:1]
        if kind not in {"+", "-", " "}:
            continue
        lines += 1
        size += len(raw)
        if lines > MAX_DIFF_LINES or size > MAX_DIFF_BYTES:
            result["truncated"] = True
            break
        if kind == "+":
            hunk["lines"].append({"kind": "add", "old": None, "new": new, "text": raw[1:]})
            new += 1
        elif kind == "-":
            hunk["lines"].append({"kind": "del", "old": old, "new": None, "text": raw[1:]})
            old += 1
        else:
            hunk["lines"].append({"kind": "context", "old": old, "new": new, "text": raw[1:]})
            old += 1
            new += 1
    return result


def file_diff(folder, name, area, path=None):
    """The unified diff of one changed file. The name must be in the current change list."""
    known = {(item["path"], item["area"]): item for item in changes(folder, path)[0]}
    entry = known.get((name, area))
    if entry is None:
        raise web.HTTPConflict(text="That file has no changes any more. Refresh the list.")
    if entry["binary"]:
        return {"path": name, "area": area, "binary": True, "hunks": [], "truncated": False}
    if area == "untracked":
        root = Path(text(run(folder, "rev-parse", "--show-toplevel", path=path)[1]))
        try:
            descriptor = os.open(root / name, os.O_RDONLY | os.O_NOFOLLOW)
            with os.fdopen(descriptor, "rb") as handle:
                data = handle.read(MAX_DIFF_BYTES + 1)
        except OSError:
            raise web.HTTPConflict(text="The host could not read that file.") from None
        truncated = len(data) > MAX_DIFF_BYTES
        lines = data[:MAX_DIFF_BYTES].decode("utf-8", errors="replace").split("\n")
        if lines and lines[-1] == "":
            lines.pop()
        shown = lines[:MAX_DIFF_LINES]
        truncated = truncated or len(lines) > len(shown)
        hunk = {"header": f"@@ -0,0 +1,{len(shown)} @@", "lines": [
            {"kind": "add", "old": None, "new": number, "text": line} for number, line in enumerate(shown, 1)]}
        return {"path": name, "area": area, "binary": False, "hunks": [hunk] if shown else [], "truncated": truncated}
    arguments = ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "-U3", "-M"]
    if area == "staged":
        arguments.append("--cached")
    _, out, _ = run(folder, *arguments, "--", name, path=path)
    return {"path": name, "area": area, **parse_unified(out)}


# ---- Base, commits and remote -------------------------------------------------------------------------

def default_branch(folder, path=None):
    code, out, _ = run(folder, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD", path=path, check=False)
    if code == 0 and text(out):
        return text(out).removeprefix("origin/")
    for candidate in ("main", "master"):
        if run(folder, "show-ref", "--verify", "--quiet", f"refs/heads/{candidate}", path=path, check=False)[0] == 0:
            return candidate
    return None


def base_reference(folder, base_branch, path=None):
    """The ref to compare a session's commits against: its recorded base branch, else the default branch."""
    for name in (base_branch, default_branch(folder, path)):
        if name:
            for ref in (f"refs/heads/{name}", f"refs/remotes/origin/{name}"):
                if run(folder, "show-ref", "--verify", "--quiet", ref, path=path, check=False)[0] == 0:
                    return name, ref
    return None, None


def commits(folder, reference, path=None):
    if reference is None:
        return []
    code, out, _ = run(folder, "log", f"{reference}..HEAD", f"-n{MAX_COMMITS}", "--format=%H%x1f%h%x1f%s%x1f%an%x1f%at",
                       path=path, check=False)
    if code:
        return []
    result = []
    for line in text(out).splitlines():
        fields = line.split("\x1f")
        if len(fields) == 5 and fields[4].isdecimal():
            result.append({"sha": fields[0], "short": fields[1], "subject": fields[2], "author": fields[3],
                           "date": int(fields[4])})
    return result


def count_unpushed(folder, base=None, path=None):
    """Commits reachable from HEAD that no remote-tracking branch has and that were not already there at `base`."""
    code, out, _ = run(folder, "rev-list", "--count", "HEAD", "--not", "--remotes", *([base] if base else []),
                       path=path, check=False)
    return int(text(out)) if code == 0 and text(out).isdecimal() else 0


def remote_of(folder, path=None):
    """The remote a push would use and its address, with an https form for hosts reached over ssh."""
    code, out, _ = run(folder, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}", path=path, check=False)
    remote = text(out).split("/", 1)[0] if code == 0 and "/" in text(out) else None
    code, out, _ = run(folder, "remote", path=path, check=False)
    names = text(out).split()
    if remote not in names:
        remote = "origin" if "origin" in names else (names[0] if len(names) == 1 else None)
    if remote is None:
        return None
    code, out, _ = run(folder, "remote", "get-url", remote, path=path, check=False)
    url = text(out)
    if code or not url:
        return None
    info = {"name": remote, "url": redact_url(url), **https_form(url)}
    return info


def redact_url(url):
    return re.sub(r"//[^/@]*@", "//", url) if "://" in url and not url.startswith("ssh://") else url


def https_form(url):
    """{"https_url", "host", "rewrite"} for a remote address; "rewrite" is the prefix to swap for https."""
    scp = re.fullmatch(r"(?:[A-Za-z0-9._-]+@)?([A-Za-z0-9.-]+):(?!//)(.+)", url)
    if scp:
        host, rest = scp[1], scp[2].removeprefix("/").removesuffix("/")
        prefix = url[:len(url) - len(scp[2])]
        return {"https_url": f"https://{host}/{rest}", "host": host, "rewrite": prefix}
    parts = urlsplit(url)
    if not parts.hostname:
        return {"https_url": None, "host": None, "rewrite": None}
    host = parts.hostname
    if parts.scheme == "https":
        if parts.username or parts.password:
            return {"https_url": None, "host": host, "rewrite": None}
        port = f":{parts.port}" if parts.port else ""
        return {"https_url": f"https://{host}{port}{parts.path}", "host": host, "rewrite": None}
    if parts.scheme in {"ssh", "git+ssh", "ssh+git"}:
        user = f"{parts.username}@" if parts.username else ""
        return {"https_url": f"https://{host}{parts.path}", "host": host,
                "rewrite": f"{parts.scheme}://{user}{host}{f':{parts.port}' if parts.port else ''}/"}
    return {"https_url": None, "host": host, "rewrite": None}


def summary(folder, recorded, path=None):
    """Everything the Changes view needs in one reply. `recorded` is what the host saved for a Terminal worktree."""
    repo = repo_of(folder, path)
    if repo is None:
        raise web.HTTPConflict(text="This session is not in a git repository.")
    files, truncated = changes(folder, path)
    base_name, reference = base_reference(folder, (recorded or {}).get("base_branch"), path)
    code, up, _ = run(folder, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}", path=path, check=False)
    upstream = text(up) if code == 0 else None
    ahead = behind = 0
    if upstream:
        _, counts, _ = run(folder, "rev-list", "--left-right", "--count", f"HEAD...{upstream}", path=path, check=False)
        parts = text(counts).split()
        if len(parts) == 2 and all(part.isdecimal() for part in parts):
            ahead, behind = int(parts[0]), int(parts[1])
    remote = remote_of(folder, path)
    history = commits(folder, reference, path)
    return {"repo": repo.name, "root": str(repo.root), "branch": repo.branch, "head": repo.head,
            "worktree": recorded is not None, "linked": repo.linked, "base": base_name,
            "files": files, "files_truncated": truncated, "commits": history,
            "upstream": upstream, "ahead": ahead, "behind": behind, "unpushed": count_unpushed(folder, (recorded or {}).get("base"), path),
            "remote": remote,
            "draft": draft_pull_request(repo.branch, history)}


def draft_pull_request(branch, history):
    """A starting title and description from the branch's commits. Plain text, nothing generated."""
    if not history:
        return {"title": (branch or "").replace("-", " ").replace("/", ": ", 1), "body": ""}
    ordered = list(reversed(history))
    title = ordered[0]["subject"] if len(ordered) == 1 else (branch or ordered[0]["subject"]).replace("-", " ")
    body = "\n".join(f"- {item['subject']}" for item in ordered)
    return {"title": title, "body": body}


# ---- Commit, push, remove -----------------------------------------------------------------------------

def commit_all(folder, message, path=None):
    if not isinstance(message, str) or not message.strip() or len(message) > MAX_MESSAGE or "\x00" in message:
        raise web.HTTPBadRequest(text="Enter a commit message.")
    run(folder, "add", "-A", path=path, timeout=120, error="Git could not stage the changes.")
    if run(folder, "diff", "--cached", "--quiet", path=path, check=False)[0] == 0:
        raise web.HTTPConflict(text="There is nothing to commit.")
    # Hooks run: there is deliberately no --no-verify. A failing hook comes back as the error.
    code, out, detail = run(folder, "commit", "-m", message.strip(), path=path, timeout=300, check=False)
    if code:
        output = tail("\n".join(part for part in (text(out), detail) if part), 20)
        raise web.HTTPConflict(text=f"Git did not commit.\n{output}".strip())
    _, sha, _ = run(folder, "rev-parse", "--short", "HEAD", path=path)
    return text(sha)


def check_credentials(context):
    """Accept only GitPont's own shape: one `-c credential.helper=…` pair and its three environment values."""
    if not isinstance(context, dict):
        raise web.HTTPBadRequest(text="Push needs the GitPont credential context.")
    prefix, environment = context.get("arguments_prefix"), context.get("environment")
    if (not isinstance(prefix, list) or len(prefix) != 2 or prefix[0] != "-c"
            or not isinstance(prefix[1], str) or not prefix[1].startswith("credential.helper=")
            or len(prefix[1]) > 1000 or "\n" in prefix[1]):
        raise web.HTTPBadRequest(text="Push needs the GitPont credential context.")
    if (not isinstance(environment, dict) or not set(environment) <= CREDENTIAL_ENVIRONMENT
            or not {"GITPONT_USERNAME", "GITPONT_TOKEN"} <= set(environment)
            or not all(isinstance(value, str) and len(value) <= 4096 and "\x00" not in value
                       for value in environment.values())):
        raise web.HTTPBadRequest(text="Push needs the GitPont credential context.")
    return prefix, environment


def push(folder, context, path=None):
    """Push the current branch with GitPont's credentials, which are used for this one command only.

    The first `credential.helper=` empties any helper from the host's own git config, so the host's stored
    credentials are never used and GitPont is the only source."""
    prefix, environment = check_credentials(context)
    repo = repo_of(folder, path)
    if repo is None or repo.branch is None:
        raise web.HTTPConflict(text="Check out a branch before pushing.")
    remote = remote_of(folder, path)
    if remote is None:
        raise web.HTTPConflict(text="This repository has no remote to push to.")
    if remote["https_url"] is None:
        raise web.HTTPConflict(text="This remote cannot be reached over https, which GitPont credentials need.")
    rewrite = ["-c", f"url.https://{remote['host']}/.insteadOf={remote['rewrite']}"] if remote["rewrite"] else []
    code, _, detail = run(folder, "push", "--set-upstream", remote["name"], f"refs/heads/{repo.branch}:refs/heads/{repo.branch}",
                          path=path, extra=environment, prefix=["-c", "credential.helper=", *prefix, *rewrite],
                          timeout=300, check=False)
    if code:
        message = detail
        for secret in (environment["GITPONT_TOKEN"],):
            if secret:
                message = message.replace(secret, "***")
        raise web.HTTPConflict(text=f"Git could not push.\n{tail(message)}".strip())
    return {"branch": repo.branch, "remote": remote["name"]}


def removal_check(folder, base=None, path=None):
    files, _ = changes(folder, path)
    return {"dirty": len({item["path"] for item in files}), "unpushed": count_unpushed(folder, base, path)}


def remove_worktree(repo_root, worktree, branch, *, force, delete_branch, path=None):
    run(repo_root, "worktree", "remove", *(["--force"] if force else []), str(worktree), path=path,
        timeout=120, error="Git could not remove the worktree.")
    kept = True
    if delete_branch and branch:
        code, _, _ = run(repo_root, "branch", "-D", branch, path=path, check=False)
        kept = code != 0
    return {"branch_kept": kept}
