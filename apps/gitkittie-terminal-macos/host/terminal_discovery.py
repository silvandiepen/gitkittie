"""Advertise a configured HTTPS terminal endpoint on one local interface."""
from ipaddress import IPv4Address
from urllib.parse import urlsplit

from zeroconf import IPVersion, ServiceInfo
from zeroconf.asyncio import AsyncZeroconf


SERVICE_TYPE = "_gkt-terminal._tcp.local."


class TerminalAdvertisement:
    def __init__(self, name: str, url: str, interface: str, pairing_fingerprint: str | None = None):
        address = IPv4Address(interface)
        if address.is_loopback or address.is_unspecified or address.is_multicast:
            raise ValueError("Use a local network interface address for discovery.")
        parts = urlsplit(url)
        if (parts.scheme != "https" or not parts.hostname or parts.username is not None or
                parts.query or parts.fragment or len(url.encode()) > 240):
            raise ValueError("Advertise an HTTPS address without credentials, a query or a fragment.")
        if not name or not name.isprintable() or len(name.encode()) > 63:
            raise ValueError("Choose a printable Bonjour name no longer than 63 bytes.")
        self.address = address
        properties = {"protocol": "1", "url": url}
        if pairing_fingerprint:
            properties["pairing"] = pairing_fingerprint
        self.service = ServiceInfo(
            SERVICE_TYPE, f"{name}.{SERVICE_TYPE}", addresses=[address.packed],
            port=parts.port or 443, properties=properties,
            server=f"gkt-terminal-{address.packed.hex()}.local.",
        )

    async def start(self, _app):
        self.publisher = AsyncZeroconf(interfaces=[str(self.address)], ip_version=IPVersion.V4Only)
        try:
            await self.publisher.async_register_service(self.service, allow_name_change=True)
        except BaseException:
            await self.publisher.async_close()
            raise

    async def close(self, _app):
        await self.publisher.async_close()
