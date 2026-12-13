"""Run one host-approved project job independently of the HTTP service."""

import hashlib
import json
import os
import selectors
import signal
import subprocess
import sys
import time
from pathlib import Path

import job_sandbox


def publish(path, value):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(value))
    temporary.replace(path)


def git(directory, env, *args, prefix=(), executable="git"):
    return subprocess.run([*prefix, executable, "-c", "core.hooksPath=/dev/null", "-C", str(directory), *args],
                          check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=45).stdout


def prepare_checkout(repository, checkout, env, revision, offline):
    if not offline:
        git(repository, env, "worktree", "add", "--detach", "--", str(checkout), revision)
        return
    # Give isolated workloads their own Git metadata and objects. A linked
    # worktree would reveal the path of the host repository in its .git file.
    checkout.mkdir()
    git(checkout, env, "init", "-q", "--template=")
    git(checkout, env, "-c", "protocol.file.allow=always", "fetch", "-q", "--no-tags", "--no-recurse-submodules",
        "--no-write-fetch-head", "--", str(repository), revision)
    git(checkout, env, "checkout", "-q", "--detach", revision)


def run_command(command, checkout, env, state):
    process = subprocess.Popen(command, cwd=checkout, env=env, stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    deadline = None
    drain_until = None
    cancelled = False
    with process.stdout, selectors.DefaultSelector() as selector:
        selector.register(process.stdout, selectors.EVENT_READ)
        while process.poll() is None or selector.get_map():
            if process.poll() is not None and drain_until is None:
                drain_until = time.monotonic() + .25
            if (state / "cancel").exists() and process.poll() is None:
                now = time.monotonic()
                if deadline is None:
                    cancelled = True
                    deadline = now + 3
                    try:
                        os.killpg(process.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                elif now >= deadline:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            events = selector.select(timeout=.15)
            for key, _ in events:
                data = os.read(key.fileobj.fileno(), 65536)
                if data:
                    sys.stdout.buffer.write(data)
                    sys.stdout.buffer.flush()
                else:
                    selector.unregister(key.fileobj)
            if drain_until is not None and (not events or time.monotonic() >= drain_until):
                # The profile's main process has exited. Background children
                # do not own the result or keep the output stream alive.
                break
    return process.wait(), cancelled


def worker(state):
    os.umask(0o077)
    # The exclusive claim prevents a repeated tmux submission from executing
    # the same operation, including after the HTTP daemon restarts.
    try:
        with (state / "started").open("x") as claim:
            claim.write(str(os.getpid()))
    except FileExistsError:
        return
    intent = json.loads((state / "intent.json").read_text())
    repository = Path(intent["repository"])
    checkout = state / "checkout"
    home = state / "home"
    home.mkdir()
    scratch = state / "tmp"
    scratch.mkdir()
    offline = intent.get("isolation", "trusted") == "offline"
    env = {"PATH": intent["path"], "HOME": str(home), "TERM": "xterm-256color", "LANG": "C.UTF-8",
           "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
           "GIT_NO_REPLACE_OBJECTS": "1", "TMPDIR": str(scratch)}
    result = {"state": "failed", "exit_status": None}
    failure = "Could not verify the requested revision against the approved history."
    try:
        if (state / "cancel").exists():
            result = {"state": "cancelled", "exit_status": None}
            return
        revision = intent["revision"]
        git(repository, env, "merge-base", "--is-ancestor", revision, intent["trusted_revision"])
        failure = "Could not prepare the detached worktree at the requested revision."
        prepare_checkout(repository, checkout, env, revision, offline)
        if git(checkout, env, "rev-parse", "HEAD").decode().strip() != revision:
            raise ValueError("The checkout did not match the requested revision.")
        if intent["snapshot_digest"]:
            failure = "Could not apply the approved snapshot to the requested revision."
            patch_path = state / "snapshot.patch"
            if hashlib.sha256(patch_path.read_bytes()).hexdigest() != intent["snapshot_digest"]:
                raise ValueError("The snapshot no longer matches its recorded digest.")
            git(checkout, env, "apply", "--index", "--binary", "--", str(patch_path))
        if (state / "cancel").exists():
            result = {"state": "cancelled", "exit_status": None}
            return
        failure = "Could not prepare the required offline sandbox."
        prefix = job_sandbox.offline_prefix(checkout, home, scratch, intent.get("read_only_files", ())) if offline else []
        git_bin = (subprocess.check_output(["/usr/bin/xcrun", "--find", "git"], text=True, timeout=5).strip()
                   if offline and sys.platform == "darwin" else "git")
        if offline:
            # Verify the OS runner before the profile command. An unavailable
            # or unusable sandbox never falls back to a naked execution.
            git(checkout, env, "rev-parse", "HEAD", prefix=prefix, executable=git_bin)
        if task_digest := intent.get("task_digest"):
            failure = "Could not verify the submitted agent task."
            task = (state / "task.txt").read_bytes()
            if not offline or intent.get("kind") != "agent" or hashlib.sha256(task).hexdigest() != task_digest:
                raise ValueError("The agent task did not match its recorded digest.")
            task_file = home / "task.txt"
            task_file.write_bytes(task)
            env["GITKITTIE_TASK_FILE"] = str(task_file)
        publish(state / "running.json", {"revision": revision, "snapshot_digest": intent["snapshot_digest"]})
        print(f"Running {intent['profile']} at {revision}", flush=True)
        failure = "Could not start the approved command."
        code, cancelled = run_command([*prefix, *intent["command"]], checkout, env, state)
        result = {"state": "cancelled" if cancelled else "succeeded" if code == 0 else "failed",
                  "exit_status": code, "revision": revision, "snapshot_digest": intent["snapshot_digest"]}
        git(checkout, env, "add", "-A", "--", ".", prefix=prefix, executable=git_bin)
        patch = git(checkout, env, "diff", "--cached", "--binary", "--no-ext-diff", "--no-textconv", revision, "--",
                    prefix=prefix, executable=git_bin)
        if patch and len(patch) <= 4 * 1024 * 1024:
            (state / "changes.patch").write_bytes(patch)
            result["artifact"] = "changes.patch"
        elif patch:
            result["artifact_error"] = "Changes exceeded the downloadable patch limit."
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        result["message"] = failure if "revision" not in result else "Could not collect the job's changes."
        print(f"{result['message']} ({type(error).__name__})", flush=True)
    finally:
        publish(state / "result.json", result)
        print(f"Job {result['state']}", flush=True)


if __name__ == "__main__":
    worker(Path(sys.argv[1]).resolve())
