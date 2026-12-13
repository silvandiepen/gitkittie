"""Issue, redeem, and revoke GitKittie Terminal device invitations."""
import argparse
from enum import IntEnum
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import sqlite3
import ssl
import stat
import time
from urllib.parse import urlsplit
from uuid import uuid4

SECRET = re.compile(r"[A-Za-z0-9_-]{43}")
DEVICE_PREFIX = "pair:"
INVITE_LIFETIME = 600
PEM_CERTIFICATE = re.compile(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", re.DOTALL)


class SessionAccess(IntEnum):
    INPUT = 0
    CLOSE = 1
    RESTART = 2


def digest(secret):
    return hashlib.sha256(secret.encode("ascii")).digest()

def host_name(value):
    name = value.strip()
    if not name or len(name) > 80 or not name.isprintable():
        raise ValueError("Choose a printable host name of at most 80 characters.")
    return name

def certificate_pin(certificate):
    match = PEM_CERTIFICATE.search(certificate.read_text())
    if not match:
        raise ValueError("No PEM certificate found.")
    return hashlib.sha256(ssl.PEM_cert_to_DER_cert(match[0])).hexdigest()

class PairingStore:
    def __init__(self, path):
        descriptor = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            attributes = os.fstat(descriptor)
            if not stat.S_ISREG(attributes.st_mode) or attributes.st_uid != os.getuid() or attributes.st_mode & 0o077:
                raise ValueError("The pairing database must be owned by this user and private (0600).")
            self.db = sqlite3.connect(path, timeout=1, isolation_level="IMMEDIATE")
        finally:
            os.close(descriptor)
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS invitations (
                secret BLOB PRIMARY KEY, name TEXT NOT NULL, expires INTEGER NOT NULL, control INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS devices (
                id TEXT PRIMARY KEY, name TEXT NOT NULL, token BLOB UNIQUE NOT NULL, control INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS device_close_access (
                id TEXT PRIMARY KEY, allowed INTEGER NOT NULL
            );
        """)

    def invite(self, url, name, control, certificate=None, display_name=None):
        parts = urlsplit(url)
        if (parts.scheme != "https" or not parts.hostname or parts.username is not None or
                parts.query or parts.fragment or len(url.encode()) > 240):
            raise ValueError("Use the host’s HTTPS address without a query or fragment.")
        if not name.strip() or not name.isprintable() or len(name) > 80:
            raise ValueError("Choose a printable device name of at most 80 characters.")
        pin = certificate_pin(certificate) if certificate is not None else None
        secret = secrets.token_urlsafe(32)
        with self.db:
            self.db.execute("DELETE FROM invitations WHERE expires <= ?", (int(time.time()),))
            self.db.execute("INSERT INTO invitations VALUES (?, ?, ?, ?)",
                            (digest(secret), name.strip(), int(time.time()) + INVITE_LIFETIME, control))
        result = {"version": 1, "url": url, "secret": secret}
        if display_name:
            result["host_name"] = host_name(display_name)
        if pin is not None:
            result["certificate_sha256"] = pin
        return result

    def redeem(self, secret):
        if not isinstance(secret, str) or not SECRET.fullmatch(secret):
            return None
        with self.db:
            invitation = self.db.execute("DELETE FROM invitations WHERE secret = ? AND expires > ? "
                                         "RETURNING name, control", (digest(secret), int(time.time()))).fetchone()
            if invitation is None:
                return None
            name, control = invitation
            device, token = uuid4().hex, secrets.token_urlsafe(32)
            self.db.execute("INSERT INTO devices (id, name, token, control) VALUES (?, ?, ?, ?)", (device, name, digest(token), control))
        return token

    def approve(self, verifier, name):
        with self.db:
            return self.db.execute("INSERT OR IGNORE INTO devices (id, name, token, control) VALUES (?, ?, ?, ?)",
                                   (uuid4().hex, name, verifier, True)).rowcount == 1

    def lookup(self, token):
        if not SECRET.fullmatch(token):
            return None
        return self.db.execute("""
            SELECT devices.id, name, control, COALESCE(allowed, 0)
            FROM devices LEFT JOIN device_close_access USING (id) WHERE token = ?
        """, (digest(token),)).fetchone()

    def active_devices(self):
        return dict(self.db.execute("""
            SELECT devices.id, CASE WHEN control = 1 THEN COALESCE(allowed, 0) ELSE 0 END
            FROM devices LEFT JOIN device_close_access USING (id)
        """))

    def devices(self):
        return self.db.execute("""
            SELECT devices.id, name, control, COALESCE(allowed, 0)
            FROM devices LEFT JOIN device_close_access USING (id) ORDER BY name COLLATE NOCASE, devices.id
        """).fetchall()

    def set_session_access(self, identity, access: SessionAccess):
        with self.db:
            return self.db.execute("""
                INSERT INTO device_close_access (id, allowed)
                SELECT id, ? FROM devices WHERE id = ? AND control = 1
                ON CONFLICT (id) DO UPDATE SET allowed = excluded.allowed
            """, (access, identity)).rowcount == 1

    def revoke(self, identity):
        with self.db:
            self.db.execute("DELETE FROM device_close_access WHERE id = ?", (identity,))
            return self.db.execute("DELETE FROM devices WHERE id = ?", (identity,)).rowcount == 1

    def close(self):
        self.db.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store", type=Path, required=True)
    commands = parser.add_subparsers(dest="action", required=True)
    invite = commands.add_parser("invite")
    invite.add_argument("--url", required=True)
    invite.add_argument("--device", required=True)
    invite.add_argument("--certificate", type=Path, help="Pin the host's certificate for direct TLS")
    invite.add_argument("--view-only", action="store_true")
    invite.add_argument("--host-name", type=host_name)
    commands.add_parser("devices")
    revoke = commands.add_parser("revoke")
    revoke.add_argument("id")
    access = commands.add_parser("session-access")
    access.add_argument("id")
    access.add_argument("permission", choices=("input", "close", "restart"))
    args = parser.parse_args()
    try:
        store = PairingStore(args.store)
        try:
            if args.action == "invite":
                print(json.dumps(store.invite(args.url, args.device, not args.view_only, args.certificate, args.host_name)))
            elif args.action == "devices":
                for identity, name, control, session_access in store.devices():
                    permissions = "control and new shells" if control else "view only"
                    if session_access >= SessionAccess.CLOSE:
                        permissions += ", close sessions"
                    if session_access == SessionAccess.RESTART:
                        permissions += ", restart panes"
                    print(f"{identity}\t{name}\t{permissions}")
            elif args.action == "session-access":
                if not store.set_session_access(args.id, SessionAccess[args.permission.upper()]):
                    parser.error("Choose a paired device with input access.")
            elif not store.revoke(args.id):
                parser.error("No paired device with that ID.")
        finally:
            store.close()
    except (OSError, sqlite3.Error, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
