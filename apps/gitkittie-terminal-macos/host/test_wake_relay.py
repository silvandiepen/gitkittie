import http.client
import json
import socket
import threading
import unittest
from http.server import ThreadingHTTPServer

from wake_relay import WakeRelay, handler_for


class WakeRelayTests(unittest.TestCase):
    def test_registered_hosts_and_authenticated_dispatch(self):
        relay = WakeRelay({
            "users": ["owner@example.test"],
            "hosts": {"air": {"mac": "02:00:00:00:00:07", "source": "127.0.0.1"}},
        })
        received = []
        relay.wake = received.append
        with ThreadingHTTPServer(("127.0.0.1", 0), handler_for(relay)) as server:
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                def post(path, headers):
                    client = http.client.HTTPConnection(*server.server_address, timeout=2)
                    try:
                        client.request("POST", path, headers=headers)
                        response = client.getresponse()
                        return response.status, json.loads(response.read())
                    finally:
                        client.close()

                owner = {"Tailscale-User-Login": "owner@example.test"}
                path = "/v1/hosts/air/wake"
                self.assertEqual(post(path, {})[0], 403)
                self.assertEqual(post(path, {"Tailscale-User-Login": "other@example.test"})[0], 403)
                self.assertEqual(post("/v1/hosts/unknown/wake", owner)[0], 404)
                self.assertEqual(post(path, owner), (202, {"status": "requested"}))
                self.assertEqual(received, ["air"])
            finally:
                server.shutdown()
                thread.join()

    def test_broadcast_sends_magic_packet_and_throttles_repeats(self):
        relay = WakeRelay({
            "users": ["owner@example.test"],
            "hosts": {"air": {"mac": "02:00:00:00:00:07", "source": "127.0.0.1"}},
        })
        source, broadcast, packet = relay.targets["air"]
        self.assertEqual(broadcast, "127.0.0.255")
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as receiver:
            receiver.bind((source, 0))
            receiver.settimeout(0.25)
            # Exercise the actual UDP send on an unprivileged test port.
            from unittest.mock import patch
            real_socket = socket.socket
            def test_sender(*args):
                class Sender(real_socket):
                    def sendto(self, data, destination):
                        return super().sendto(data, receiver.getsockname())
                return Sender(*args)
            with patch("wake_relay.socket.socket", side_effect=test_sender):
                relay.wake("air")
                relay.wake("air")
            self.assertEqual(receiver.recv(102), b"\xff" * 6 + bytes.fromhex("020000000007") * 16)
            with self.assertRaises(TimeoutError):
                receiver.recv(102)


if __name__ == "__main__":
    unittest.main()
