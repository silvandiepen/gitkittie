"""Private Wake-on-LAN relay behind Tailscale Serve."""
import argparse
import ipaddress
import json
import re
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

WAKE_PATH = re.compile(r"/v1/hosts/([a-z0-9][a-z0-9-]{0,62})/wake")
MAC = re.compile(r"(?:[a-fA-F0-9]{2}:){5}[a-fA-F0-9]{2}")


class WakeRelay:
    def __init__(self, config):
        users = config["users"]
        if not isinstance(users, list) or not users or any(not isinstance(user, str) or not user for user in users):
            raise ValueError("Configure at least one approved Tailscale login.")
        self.users = frozenset(users)
        self.targets = {}
        for name, target in config["hosts"].items():
            if not WAKE_PATH.fullmatch(f"/v1/hosts/{name}/wake") or not MAC.fullmatch(target["mac"]):
                raise ValueError("Each wake target needs a valid host ID and hardware address.")
            source = ipaddress.IPv4Address(target["source"])
            network = ipaddress.IPv4Interface(f"{source}/{target.get('prefix', 24)}").network
            if not source.is_private or network.prefixlen not in range(16, 31):
                raise ValueError("Use a private LAN address and its subnet prefix.")
            packet = b"\xff" * 6 + bytes.fromhex(target["mac"].replace(":", "")) * 16
            self.targets[name] = (str(source), str(network.broadcast_address), packet)
        if not self.targets:
            raise ValueError("Configure at least one wake target.")
        self.last_sent = {}
        self.lock = threading.Lock()

    def wake(self, name):
        source, destination, packet = self.targets[name]
        with self.lock:
            now = time.monotonic()
            if now - self.last_sent.get(name, float("-inf")) < 15:
                return
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
                sender.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
                sender.bind((source, 0))
                sender.sendto(packet, (destination, 9))
            self.last_sent[name] = now


def handler_for(relay):
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            if self.headers.get("Tailscale-User-Login") not in relay.users:
                self.reply(403, "This account cannot wake hosts.")
                return
            if self.headers.get("Content-Length", "0") != "0" or self.headers.get("Transfer-Encoding"):
                self.reply(400, "Wake requests do not take a body.")
                return
            match = WAKE_PATH.fullmatch(self.path)
            if match is None or match[1] not in relay.targets:
                self.reply(404, "This host is not registered for wake.")
                return
            try:
                relay.wake(match[1])
            except OSError:
                self.reply(503, "The relay could not send a wake packet on its LAN.")
                return
            self.reply(202, "requested")

        def reply(self, status, message):
            payload = json.dumps({"status" if status == 202 else "message": message}).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(payload)

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--port", type=int, default=47846)
    args = parser.parse_args()
    relay = WakeRelay(json.loads(args.config.read_text()))
    with ThreadingHTTPServer(("127.0.0.1", args.port), handler_for(relay)) as server:
        server.serve_forever()


if __name__ == "__main__":
    main()
