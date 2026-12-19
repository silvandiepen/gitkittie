"""Local service manager bundled with the Mac app."""
import argparse
import json
import os
from pathlib import Path
import secrets
import select
import signal
import socket
import sqlite3
import stat
import subprocess
import sys
import threading
import time

import psutil

from claude_usage import main as record_claude_usage
from focus import main as report_focus
from report_codex_activity import main as report_activity
from terminal_host import main as run_host
from terminal_pairing import PairingStore, SessionAccess, certificate_pin

LOCAL_PORT = 47842
LAN_PORT = 47843
RELAY_PORT = 47845
NOTE_EXIT_STATUS = 0x04000000  # Darwin sys/event.h NOTE_EXITSTATUS
LOCAL_NAME = "This Mac"
PREVIOUS_TMUX_CONFIG = (
    'set -g status off\n'
    'set -g default-terminal "tmux-256color"\n'
    'set -as terminal-features ",xterm-256color:RGB"\n'
    'set-environment -g COLORTERM truecolor\n'
)
TMUX_CONFIG = PREVIOUS_TMUX_CONFIG + 'set-environment -gu NO_COLOR\n'


class DesktopState:
    def __init__(self, root):
        self.root = root
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        mode = root.lstat()
        if not stat.S_ISDIR(mode.st_mode) or mode.st_uid != os.getuid() or mode.st_mode & 0o077:
            raise ValueError("Server state must be a private directory owned by you.")
        self.credentials = root / "local-device.json"
        self.pairings = root / "pairings.sqlite3"
        self.certificate = root / "certificate.pem"
        self.key = root / "key.pem"
        self.terminal_socket = root / "tmux.sock"
        self.tmux_config = root / "tmux.conf"

    def local_token(self):
        try:
            with self.credentials.open("x") as stream:
                json.dump({LOCAL_NAME: {"token": secrets.token_urlsafe(32), "control": True,
                                        "shell": True, "restart": True}}, stream)
        except FileExistsError:
            pass
        credentials = json.loads(self.credentials.read_text())
        return credentials[LOCAL_NAME]["token"]

    @staticmethod
    def local_interface():
        interfaces = psutil.net_if_stats()
        for name, entries in sorted(psutil.net_if_addrs().items()):
            if not name.startswith("en") or not interfaces[name].isup:
                continue
            for address in entries:
                if address.family == socket.AF_INET and not address.address.startswith("169.254."):
                    return address.address
        raise ValueError("Connect this Mac to a local network to turn on Server Mode.")

    def prepare_certificate(self, address):
        if self.certificate.is_file() and self.key.is_file():
            result = subprocess.run(["/usr/bin/openssl", "x509", "-checkend", "86400",
                                     "-noout", "-in", str(self.certificate)], capture_output=True)
            if result.returncode == 0:
                return
        subprocess.run(["/usr/bin/openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-x509",
                        "-sha256", "-days", "365", "-subj", f"/CN={address}", "-addext",
                        f"subjectAltName=IP:{address}", "-keyout", str(self.key),
                        "-out", str(self.certificate)], check=True, stdout=subprocess.DEVNULL)

    def ready(self, network):
        config = {"name": LOCAL_NAME, "address": f"http://127.0.0.1:{LOCAL_PORT}", "token": self.local_token()}
        if network:
            ip = self.local_interface()
            self.prepare_certificate(ip)
            label = f"{socket.gethostname().split('.')[0]} · Terminal"
            while len(label.encode()) > 63:
                label = label[:-1]
            config.update(lan_address=ip, lan_url=f"https://{ip}:{LAN_PORT}", lan_name=label,
                          certificate_sha256=certificate_pin(self.certificate))
        return config

    def prepare_tmux(self, tmux):
        migrated = False
        try:
            with self.tmux_config.open("x") as stream:
                stream.write(TMUX_CONFIG)
        except FileExistsError:
            if self.tmux_config.read_text() in ("set -g status off\n", PREVIOUS_TMUX_CONFIG):
                self.tmux_config.write_text(TMUX_CONFIG)
                migrated = True
        if migrated and self.terminal_socket.is_socket():
            result = subprocess.run([tmux, "-N", "-S", str(self.terminal_socket), "source-file", str(self.tmux_config)],
                                    capture_output=True, text=True, timeout=5)
            if result.returncode and "no server running" not in result.stderr:
                raise ValueError(result.stderr.strip() or "Could not reload managed tmux settings.")

    def serve(self, config):
        runtime = getattr(sys, "_MEIPASS", None)
        tmux = str(Path(runtime) / "bin" / "tmux") if runtime else "tmux"
        if runtime:
            os.environ["TERMINFO"] = str(Path(runtime) / "terminfo")
        self.prepare_tmux(tmux)
        args = ["--credentials", str(self.credentials), "--pairing-store", str(self.pairings),
                "--tmux", tmux, "--tmux-config", str(self.tmux_config),
                "--no-default", "--socket", str(self.terminal_socket)]
        if "lan_address" in config:
            args += ["--local-port", str(LOCAL_PORT), "--bind-address", config["lan_address"], "--follow-interfaces",
                     "--relay-port", str(RELAY_PORT),
                     "--name", config["lan_name"],
                     "--port", str(LAN_PORT), "--tls-certificate", str(self.certificate), "--tls-key", str(self.key)]
        else:
            args += ["--port", str(LOCAL_PORT)]
        boot_id = subprocess.check_output(["/usr/sbin/sysctl", "-n", "kern.bootsessionuuid"],
                                          text=True, timeout=5).strip() if sys.platform == "darwin" else None
        run_host(args, boot_id=boot_id)


def wait_for_exit(pid, *, status=False):
    queue = select.kqueue()
    try:
        flags = select.KQ_NOTE_EXIT | (NOTE_EXIT_STATUS if status else 0)
        event = select.kevent(pid, filter=select.KQ_FILTER_PROC, flags=select.KQ_EV_ADD, fflags=flags)
        queue.control([event], 0, 0)
        ended, = queue.control(None, 1)
        return ended.data if ended.fflags & NOTE_EXIT_STATUS else None
    finally:
        queue.close()


def stop_when_app_exits(pid):
    try:
        wait_for_exit(pid)
    except ProcessLookupError:
        pass
    os.kill(os.getpid(), signal.SIGTERM)


def reopen_after_crash(state, pid):
    executable = Path(psutil.Process(pid).exe())
    bundle = executable.parents[2]
    if bundle.suffix != ".app" or executable.parent != bundle / "Contents/MacOS":
        raise ValueError("Crash recovery needs to run from the Terminal app.")
    status = wait_for_exit(pid, status=True)
    failures = {signal.SIGABRT, signal.SIGBUS, signal.SIGFPE, signal.SIGILL, signal.SIGSEGV, signal.SIGTRAP}
    if status is None or not os.WIFSIGNALED(status) or os.WTERMSIG(status) not in failures:
        return
    last_reopen = state.root / "last-crash-reopen"
    now = time.time()
    if last_reopen.exists() and 0 <= now - float(last_reopen.read_text()) < 90:
        return
    last_reopen.write_text(str(now))
    # Let the old helper release its local listener before the app starts.
    for _ in range(20):
        try:
            with socket.create_connection(("127.0.0.1", LOCAL_PORT), timeout=0.15):
                time.sleep(0.15)
        except OSError:
            break
    subprocess.run(["/usr/bin/open", "-a", str(bundle)], check=True, timeout=10)


def main():
    if sys.argv[1:2] == ["agent-activity"]:
        runtime = getattr(sys, "_MEIPASS", None)
        entry = [sys.executable] if runtime else [sys.executable, str(Path(__file__).resolve())]
        tmux = str(Path(runtime) / "bin" / "tmux") if runtime else "tmux"
        return report_activity(sys.argv[2:], entry_point=[*entry, "agent-activity"], tmux=tmux)
    if sys.argv[1:2] == ["focus"]:
        runtime = getattr(sys, "_MEIPASS", None)
        return report_focus(sys.argv[2:], tmux=str(Path(runtime) / "bin" / "tmux") if runtime else "tmux")
    if sys.argv[1:2] == ["claude-statusline"]:
        return record_claude_usage(sys.argv[2:])
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", type=Path, required=True)
    parser.add_argument("--network", action="store_true")
    parser.add_argument("--app-pid", type=int)
    parser.add_argument("--device", default="Paired device")
    parser.add_argument("--device-id")
    parser.add_argument("--access", choices=("input", "close", "restart"))
    parser.add_argument("--invite-url", help="HTTPS URL of a private reverse proxy")
    parser.add_argument("operation", choices=("prepare", "serve", "invite", "devices", "revoke", "session-access", "watch-app"))
    args = parser.parse_args()
    try:
        state = DesktopState(args.state)
        if args.operation == "prepare":
            print(json.dumps(state.ready(args.network)))
            return
        if args.app_pid is not None and (sys.platform != "darwin" or args.app_pid != os.getppid()):
            raise ValueError("The desktop helper must be started by its Terminal app.")
        if args.operation == "watch-app":
            if args.app_pid is None:
                raise ValueError("Crash recovery needs its Terminal process ID.")
            reopen_after_crash(state, args.app_pid)
            return
        if args.operation == "serve":
            if args.app_pid is not None:
                threading.Thread(target=stop_when_app_exits, args=(args.app_pid,), daemon=True).start()
            state.serve(state.ready(args.network))
            return
        store = PairingStore(state.pairings)
        try:
            if args.operation == "invite":
                config = state.ready(True)
                address = args.invite_url or config["lan_url"]
                certificate = None if args.invite_url else state.certificate
                print(json.dumps(store.invite(address, args.device, True, certificate, config["lan_name"])))
            elif args.operation == "devices":
                print_devices(store)
            elif not args.device_id:
                parser.error("Specify a paired device.")
            elif args.operation == "revoke":
                store.revoke(args.device_id)
                print_devices(store)
            else:
                if args.access is None:
                    parser.error("Choose the device’s session access.")
                if not store.set_session_access(args.device_id, SessionAccess[args.access.upper()]):
                    parser.error("Choose a paired device with input access.")
                print_devices(store)
        finally:
            store.close()
    except (OSError, ValueError, KeyError, sqlite3.Error, subprocess.SubprocessError, psutil.NoSuchProcess) as error:
        parser.error(str(error))


def print_devices(store):
    print(json.dumps([{"id": identity, "name": name, "control": bool(control),
                       "sessionAccess": SessionAccess(access).name.lower()}
                      for identity, name, control, access in store.devices()]))


if __name__ == "__main__":
    main()
