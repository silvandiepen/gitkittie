"""Interactive device pairing and development installation for GitKittie Build."""
import base64
import json
import os
import shutil
from contextlib import contextmanager

from baristore import install
from baristore.apple import gsa, portal
from baristore.device import services, session
from baristore.pairing import flow, netinfo
from baristore.sign import bundle


@contextmanager
def local_state(directory):
    previous = os.environ.get("BARISTORE_HOME")
    os.environ["BARISTORE_HOME"] = directory
    try:
        yield
    finally:
        if previous is None:
            os.environ.pop("BARISTORE_HOME", None)
        else:
            os.environ["BARISTORE_HOME"] = previous


def paired(directory):
    with local_state(directory):
        return "paired" if flow.load_record() is not None else "unpaired"


def pair(directory, interfaces, event):
    def send(kind, value):
        return event(json.dumps({"kind": kind, "value": value}))

    class Cancellation:
        def is_set(self):
            return send("cancellation", None) == "cancel"

    with local_state(directory):
        if flow.load_record() is not None:
            return "paired"
        flow.DISPLAY_NAME = "GitKittie Build"
        # BariStore expects a-Shell's ifconfig command. The host supplies the
        # same interface information via getifaddrs before entering Python.
        original_ifconfig = netinfo.run_ifconfig
        netinfo.run_ifconfig = lambda: (interfaces, "GitKittie Build")
        try:
            flow.run(send, Cancellation())
        except flow.Failed as error:
            raise RuntimeError(str(error)) from error
        finally:
            netinfo.run_ifconfig = original_ifconfig
        return "paired"


def restore_account(auth):
    info = auth["session"]
    account = gsa.Account(
        email=info["email"], adsid=info["adsid"], idms_token=info["idmsToken"],
        session_key=base64.b64decode(info["sessionKey"], validate=True),
        c=base64.b64decode(info["challenge"], validate=True),
        xcode_token=info["xcodeToken"], xcode_expiry_ms=info["expiryMilliseconds"],
    )
    route = gsa.saved_route()
    if route is None:
        raise RuntimeError("Reconnect your Apple Account before signing.")
    server, claim, advertised = route
    if advertised is None:
        advertised = gsa.anisette.advertised_for(gsa.http_client(), server, claim)
    gs = gsa.GrandSlam(server, advertised, claim)
    if not account.token_fresh():
        try:
            gsa.app_token(gs, account)
        except gsa.LoginError as error:
            raise RuntimeError("Reconnect your Apple Account to renew its developer session.") from error
    return gs, account


def renewed_authorization(auth, account):
    auth["session"].update({
        "email": account.email, "adsid": account.adsid, "idmsToken": account.idms_token,
        "sessionKey": base64.b64encode(account.session_key).decode("ascii"),
        "challenge": base64.b64encode(account.c).decode("ascii"),
        "xcodeToken": account.xcode_token, "expiryMilliseconds": account.xcode_expiry_ms,
    })
    return auth


def refresh_authorization(directory, authorization):
    with local_state(directory):
        auth = json.loads(authorization)
        gs, account = restore_account(auth)
        teams = portal.Portal(gs, account).teams()
        selected = next((team for team in teams if team.id == auth["teamID"]), None)
        if selected is None:
            raise RuntimeError("Reconnect your Apple Account to select a development team.")
        auth.update(team=selected.name, personal=selected.free,
                    hasNonPersonalTeam=any(not team.free for team in teams))
        return json.dumps(renewed_authorization(auth, account))


def sign_and_install(ipa, directory, authorization, event):
    def status(description):
        event(json.dumps({"kind": "status", "value": description}))

    with local_state(directory):
        record = flow.load_record()
        if record is None:
            raise RuntimeError("Pair this iPhone before installing a development build.")
        status("Opening the local device connection")
        connection = session.Session(record, session.endpoint(lambda _: None, False))
        try:
            if not services.developer_mode(connection):
                raise RuntimeError("Enable Developer Mode on this iPhone before installing.")
            auth = json.loads(authorization)
            gs, account = restore_account(auth)
            teams = portal.Portal(gs, account).teams()
            team = next((team for team in teams if team.id == auth["teamID"]), None)
            if team is None:
                raise RuntimeError("Your selected Apple development team is no longer available.")
            main = bundle.Ipa(ipa).main_app()
            if not main.id.startswith("app.gitkittie.generated."):
                raise RuntimeError("This installer accepts SwiftUI builds created by GitKittie Build.")
            entries = install.installed()
            existing = next((item for item in entries if item.original_id == main.id and item.team == team.id), None)
            previous = (existing.bundle_id, existing.ids) if existing else None
            name = connection.properties.get("DeviceName") or "iPhone"

            # A user must manage their existing certificates and App IDs individually.
            def ask(_title, message, _options):
                status(message)
                return None

            context = install.Context(gs, account, team, connection.udid, name, connection, ask,
                                      previous=previous)
            event(json.dumps({"kind": "stage", "value": "signing"}))
            status("Requesting development signing from Apple")
            prepared = install.prepare_and_sign(context, [None], ipa, install.Options(), status,
                                                lambda description, _: status(description))
            entry = install.Installed(
                bundle_id=prepared.main_id, original_id=main.id, name=main.name,
                version=prepared.version, ipa_path=ipa, team=team.id, expires=prepared.expires,
                ids=prepared.ids, cert_serial=prepared.cert_serial,
            )
            if event(json.dumps({"kind": "artifact", "value": "signed"})) == "keep":
                shutil.copyfile(prepared.path, os.path.join(os.path.dirname(ipa), "SignedStarter.ipa"))
            event(json.dumps({"kind": "stage", "value": "installing"}))
            install.install_signed(connection, prepared.path, entry,
                                   lambda description, _: status(description))
            return json.dumps({"bundleID": entry.bundle_id, "expires": entry.expires,
                               "authorization": json.dumps(renewed_authorization(auth, account))})
        finally:
            connection.close()
