"""What version of the Terminal host is running, for the client's device info.

`version.json` sits beside the host files and is written by `python3 host_version.py --write`, which the Mac helper
build runs and which a checkout host runs after each update. A checkout inside a git repository also reports the
last commit that touched its folder. Nothing here uses the network.
"""
from __future__ import annotations

import functools
import json
import re
import subprocess
import sys
from pathlib import Path

# Raised when the client can rely on something an older host lacks:
# 2 = agent usage endpoint and the version report itself.
# 3 = moving a session to another host (`session_move` in the inventory, /v1/session-move/...).
PROTOCOL = 3
VERSION_FILE = "version.json"
PROJECT_FILE = Path(__file__).resolve().parent.parent / "project.yml"
GIT_TIMEOUT = 2
TEXT = re.compile(r"[0-9A-Za-z][0-9A-Za-z._+-]{0,31}")


def folder():
    """Where version.json lives: the PyInstaller bundle's data folder, or this file's folder."""
    return Path(getattr(sys, "_MEIPASS", None) or Path(__file__).resolve().parent)


def project_versions(project=PROJECT_FILE):
    """The app's marketing version and build number from project.yml."""
    text = project.read_text()
    found = {key: re.search(rf'^\s*{key}:\s*"?([^"\s]+)"?\s*$', text, re.MULTILINE) for key in
             ("MARKETING_VERSION", "CURRENT_PROJECT_VERSION")}
    if not all(found.values()):
        raise ValueError("project.yml has no MARKETING_VERSION and CURRENT_PROJECT_VERSION.")
    return {"version": found["MARKETING_VERSION"].group(1), "build": found["CURRENT_PROJECT_VERSION"].group(1)}


def write(destination=None, project=PROJECT_FILE):
    path = (destination or folder()) / VERSION_FILE
    path.write_text(json.dumps(project_versions(project), indent=2) + "\n")
    return path


def git_commit(directory):
    """(short hash, commit time) of the last commit touching `directory`, or (None, None) outside a checkout."""
    try:
        result = subprocess.run(["git", "-C", str(directory), "log", "-1", "--format=%h %ct", "--", "."],
                                capture_output=True, text=True, timeout=GIT_TIMEOUT, stdin=subprocess.DEVNULL, check=True)
    except (OSError, subprocess.SubprocessError):
        return None, None
    parts = result.stdout.split()
    if len(parts) == 2 and re.fullmatch(r"[0-9a-f]{4,40}", parts[0]) and parts[1].isdecimal():
        return parts[0], int(parts[1])
    return None, None


@functools.cache
def running():
    """The report for this process, read once: it describes the code that was loaded, not later changes on disk."""
    return report()


def report(directory=None):
    """The version record served to clients. version and build are None when no version file was written."""
    directory = directory or folder()
    record = {"protocol": PROTOCOL, "version": None, "build": None, "commit": None, "committed_at": None}
    try:
        stored = json.loads((directory / VERSION_FILE).read_text())
    except (OSError, ValueError):
        stored = {}
    if isinstance(stored, dict):
        for key in ("version", "build"):
            value = stored.get(key)
            if isinstance(value, str) and TEXT.fullmatch(value):
                record[key] = value
    # A bundled helper has no repository; only a checkout does.
    if not getattr(sys, "_MEIPASS", None):
        record["commit"], record["committed_at"] = git_commit(directory)
    return record


if __name__ == "__main__":
    if sys.argv[1:] == ["--write"]:
        print(write(Path(__file__).resolve().parent))
    elif sys.argv[1:] in ([], ["--show"]):
        print(json.dumps(report(Path(__file__).resolve().parent), indent=2))
    else:
        sys.exit("Usage: host_version.py [--write | --show]")
