"""Report, read-only, whether this Mac comes back to work by itself after a restart.

Disk encryption makes a Mac stop at its unlock screen, and without automatic login it waits for someone to sign in.
Nothing here changes either setting.
"""

import subprocess
import sys
import time

CACHE_SECONDS = 3600
TIMEOUT_SECONDS = 3


def run_command(words):
    """Return (exit status, standard output), or None when the command could not run."""
    try:
        done = subprocess.run(words, capture_output=True, text=True, timeout=TIMEOUT_SECONDS, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    return done.returncode, done.stdout


def read_report(run=run_command, platform=None):
    """{"possible": bool, "reason": ...} for macOS, or None elsewhere or when a check fails."""
    if (platform or sys.platform) != "darwin":
        return None
    status = run(["/usr/bin/fdesetup", "status"])
    if status is None or status[0] != 0:
        return None
    first = status[1].strip().splitlines()[0] if status[1].strip() else ""
    if first.startswith("FileVault is On"):
        return {"possible": False, "reason": "disk-encryption"}
    if not first.startswith("FileVault is Off"):
        return None
    login = run(["/usr/bin/defaults", "read", "/Library/Preferences/com.apple.loginwindow", "autoLoginUser"])
    if login is None:
        return None
    # defaults exits non-zero when the key is not set, which means nobody is signed in automatically.
    return {"possible": True, "reason": None} if login[0] == 0 else {"possible": False, "reason": "no-automatic-login"}


class UnattendedRestart:
    def __init__(self, run=run_command, platform=None, clock=time.monotonic):
        self.run, self.platform, self.clock = run, platform, clock
        self.cached = None

    def report(self):
        now = self.clock()
        if self.cached is None or now - self.cached[0] >= CACHE_SECONDS:
            self.cached = now, read_report(self.run, self.platform)
        return self.cached[1]
