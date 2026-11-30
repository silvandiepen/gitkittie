"""OS-backed isolation for approved offline job profiles."""

import json
import os
import sys
from pathlib import Path


MAC_TOOLS = (
    "/System/Library", "/bin", "/sbin", "/usr/bin", "/usr/lib", "/usr/libexec", "/usr/share",
    "/Library/Developer/CommandLineTools/usr", "/Applications/Xcode.app/Contents/Developer/usr",
    "/opt/homebrew/bin", "/opt/homebrew/lib", "/opt/homebrew/Cellar",
)
LINUX_TOOLS = ("/bin", "/sbin", "/lib", "/lib64", "/usr/bin", "/usr/lib", "/usr/lib64", "/usr/share")
RUNNERS = {"darwin": "/usr/bin/sandbox-exec", "linux": "/usr/bin/bwrap"}
MAC_SYSCTLS = (
    "hw.activecpu", "hw.ncpu", "hw.logicalcpu", "hw.logicalcpu_max", "hw.physicalcpu", "hw.physicalcpu_max",
    "hw.memsize", "hw.pagesize", "hw.machine", "hw.cputype", "hw.cpusubtype", "hw.optional.arm64",
    "kern.argmax", "kern.osrelease", "kern.osversion", "kern.ostype", "kern.version", "kern.hostname",
)


def available():
    runner = RUNNERS.get(sys.platform)
    return runner is not None and os.access(runner, os.X_OK)


def in_readable_runtime(path):
    roots = MAC_TOOLS if sys.platform == "darwin" else LINUX_TOOLS
    return any(path.resolve().is_relative_to(Path(root).resolve()) for root in roots)


def is_approved_file(value):
    if not isinstance(value, str) or "\0" in value:
        return False
    path = Path(value)
    return path.is_absolute() and path.is_file() and str(path.resolve()) == value and path.stat().st_nlink == 1


def mac_prefix(executable, writable, files):
    def filters(kind, paths):
        return " ".join(f"({kind} {json.dumps(str(path), ensure_ascii=False)})" for path in paths)

    # Open the root directory itself for the system loader without granting
    # recursive access to it. Ancestor metadata lets tools resolve the cwd.
    ancestors = sorted({str(parent) for root in (*writable, *map(Path, files)) for parent in root.parents})
    devices = ("/dev/null", "/dev/zero", "/dev/random", "/dev/urandom")
    system_files = ("/", "/private/var/select/sh", "/private/etc/localtime")
    policy = "\n".join((
        "(version 1)",
        "(deny default)",
        "(allow process-exec process-fork)",
        "(allow signal (target same-sandbox))",
        "(allow process-info* (target same-sandbox))",
        f"(allow sysctl-read {filters('sysctl-name', MAC_SYSCTLS)})",
        f"(allow file-read-metadata {filters('literal', ancestors)})",
        f"(allow file-read* {filters('literal', (*system_files, *devices, *files))})",
        f"(allow file-read* {filters('subpath', (*MAC_TOOLS, *writable))})",
        f"(allow file-write* {filters('subpath', writable)})",
        '(allow file-write-data (literal "/dev/null"))',
        "(deny file-link)",
        "(deny system-fcntl (fcntl-command 80 110))",
    ))
    if files:
        policy += f"\n(allow file-map-executable {filters('literal', files)})"
    return [executable, "-p", policy]


def linux_prefix(executable, writable, files):
    args = [executable, "--unshare-all", "--unshare-user", "--disable-userns", "--die-with-parent", "--cap-drop", "ALL",
            "--new-session", "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp"]
    for directory in LINUX_TOOLS:
        if Path(directory).exists():
            args += ["--ro-bind", directory, directory]
    for directory in writable:
        args += ["--bind", str(directory), str(directory)]
    for file in files:
        args += ["--ro-bind", file, file]
    return [*args, "--remount-ro", "/", "--remount-ro", "/tmp", "--chdir", str(writable[0]), "--"]


def offline_prefix(checkout, home, scratch, files=()):
    if not available():
        raise ValueError("The host does not have an offline job sandbox.")
    if not all(is_approved_file(file) for file in files):
        raise ValueError("An approved offline runtime file is unavailable.")
    roots = tuple(directory.resolve(strict=True) for directory in (checkout, home, scratch))
    runner = RUNNERS[sys.platform]
    return mac_prefix(runner, roots, files) if sys.platform == "darwin" else linux_prefix(runner, roots, files)
