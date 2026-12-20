from datetime import datetime, timedelta, timezone
from pathlib import Path
from zipfile import ZipFile

from cryptography import x509
from cryptography.x509.oid import NameOID

from baristore import VERSION, crypto
from baristore.sign import bundle, codesign


def check(ipa):
    app = bundle.Ipa(ipa).main_app()
    executable = f"{app.dir}/{app.executable}"
    with ZipFile(ipa) as archive:
        binary = archive.read(executable)
        info = archive.read(f"{app.dir}/Info.plist")

    key = crypto.rsa_generate()
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "GitKittie runtime proof")])
    now = datetime.now(timezone.utc)
    certificate = (
        x509.CertificateBuilder().subject_name(name).issuer_name(name)
        .public_key(key.public_key()).serial_number(x509.random_serial_number())
        .not_valid_before(now - timedelta(minutes=1)).not_valid_after(now + timedelta(minutes=10))
        .sign(key, crypto.hashes.SHA256())
    )
    identity = codesign.Identity(
        certificate.public_bytes(crypto.serialization.Encoding.DER),
        [], key, "PROBEONLY", "GitKittie runtime proof",
    )
    signed = codesign.sign_macho(binary, codesign.Target(app.id, info_plist=info), identity)
    signature = codesign.Thin(signed, len(signed)).signature
    if not signature or signature[1] + signature[2] != len(signed):
        raise RuntimeError("The test Mach-O did not receive a valid signature load command.")
    Path(ipa).with_name("baristore-probe-test-signed.macho").write_bytes(signed)
    return f"BariStore {VERSION} loaded on iPhone. Signed the sample executable with a temporary test certificate."


def check_device_route(_ipa):
    from baristore.device import session

    if not session.looped(2):
        return "The phone started the tunnel, but its local test packets did not return."
    status = session.knock(session.LOOPBACK, session.PAIRING_PORT, 1.5)
    if status != session.ANSWERED:
        return "The local tunnel returned test packets. The default developer service port did not answer."
    return "The local tunnel returned test packets and reached this iPhone’s developer pairing service."
