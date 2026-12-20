"""GITKITTIE-213: the network listener serves the LAN and the tailnet and follows the interfaces."""
import asyncio
import unittest
from collections import namedtuple
from pathlib import Path

import terminal_host
from terminal_host import NetworkSites, network_addresses

Address = namedtuple("Address", "family address")
Stat = namedtuple("Stat", "isup")
INET = terminal_host.socket.AF_INET


class NetworkAddressTests(unittest.TestCase):
    def test_serves_the_lan_and_the_tailnet_but_not_loopback_link_local_or_down_interfaces(self):
        addresses = {
            "lo0": [Address(INET, "127.0.0.1")],
            "en0": [Address(INET, "192.168.88.5"), Address(terminal_host.socket.AF_INET6, "fe80::1")],
            "en1": [Address(INET, "169.254.3.4")],
            "en2": [Address(INET, "10.0.0.7")],
            "utun4": [Address(INET, "100.78.139.23")],
            "utun5": [Address(INET, "10.8.0.2")],
            "bridge0": [Address(INET, "192.168.2.1")],
            "awdl0": [Address(INET, "172.16.0.9")],
        }
        stats = {name: Stat(name != "en2") for name in addresses}
        self.assertEqual(network_addresses(addresses, stats), ["100.78.139.23", "192.168.88.5"])

    def test_the_pinned_certificate_does_not_depend_on_the_address(self):
        # Clients pin the certificate's SHA-256, not its subjectAltName, so one certificate serves every address.
        source = (Path(__file__).parent.parent / "Sources" / "TerminalHost.swift").read_text()
        self.assertIn("certificateSHA256", source)
        self.assertNotIn("SecPolicyCreateSSL", source)


class NetworkSitesTests(unittest.IsolatedAsyncioTestCase):
    class Site:
        def __init__(self, address):
            self.address, self.stopped = address, False

        async def stop(self):
            self.stopped = True

    async def test_sites_follow_the_interfaces_and_retry_what_cannot_be_bound(self):
        wanted, refused, started = ["192.168.88.5"], {"100.78.139.23"}, []

        async def start(address):
            if address in refused:
                raise OSError("Can't assign requested address")
            started.append(address)
            return self.Site(address)

        sites = NetworkSites(None, 47843, None, lambda: wanted, start)
        await sites.sync()
        self.assertEqual(sorted(sites.sites), ["192.168.88.5"])
        wanted.append("100.78.139.23")
        await sites.sync()
        self.assertEqual(sorted(sites.sites), ["192.168.88.5"], "a failed bind is not a site")
        refused.clear()
        await sites.sync()
        self.assertEqual(sorted(sites.sites), ["100.78.139.23", "192.168.88.5"])
        gone = sites.sites["192.168.88.5"]
        wanted[:] = ["192.168.1.20", "100.78.139.23"]
        await sites.sync()
        self.assertTrue(gone.stopped)
        self.assertEqual(sorted(sites.sites), ["100.78.139.23", "192.168.1.20"])
        self.assertEqual(started.count("100.78.139.23"), 1, "a kept address keeps its site")


class ServerOptionsTests(unittest.TestCase):
    def test_connections_do_not_set_the_keepalive_that_fails_on_a_reset_socket(self):
        self.assertEqual(terminal_host.SERVER_OPTIONS, {"tcp_keepalive": False})


if __name__ == "__main__":
    unittest.main()
