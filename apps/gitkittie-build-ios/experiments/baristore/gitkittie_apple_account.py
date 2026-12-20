"""Device-local Apple developer authorization using the bundled BariStore client."""
import base64
import json
import os

from baristore import store
from baristore.apple import gsa, portal


def sign_in(email, password, directory, request_answer):
    previous_home = os.environ.get("BARISTORE_HOME")
    os.environ["BARISTORE_HOME"] = directory
    try:
        def ask(prompt):
            return request_answer(json.dumps({
                "message": prompt.message,
                "options": [{"id": value, "name": label} for value, label in prompt.options],
                "code": True,
            }))

        gs, account = gsa.login(email, password, ask, lambda _: None, store.client())
        teams = portal.Portal(gs, account).teams()
        if not teams:
            raise RuntimeError("Apple returned no development teams for this account.")
        if len(teams) == 1:
            team = teams[0]
        else:
            answer = request_answer(json.dumps({
                "message": "Choose the team that will sign your test builds.",
                "options": [{"id": team.id, "name": team.name + (" (Personal Team)" if team.free else "")}
                            for team in teams],
                "code": False,
            }))
            team = next((team for team in teams if team.id == answer), None)
            if team is None:
                raise gsa.Cancelled()
        session = {
            "email": account.email, "adsid": account.adsid, "idmsToken": account.idms_token,
            "sessionKey": base64.b64encode(account.session_key).decode("ascii"),
            "challenge": base64.b64encode(account.c).decode("ascii"),
            "xcodeToken": account.xcode_token, "expiryMilliseconds": account.xcode_expiry_ms,
        }
        return json.dumps({
            "team": team.name,
            "teamID": team.id,
            "personal": team.free,
            "hasNonPersonalTeam": any(not available.free for available in teams),
            "session": session,
        })
    finally:
        if previous_home is None:
            os.environ.pop("BARISTORE_HOME", None)
        else:
            os.environ["BARISTORE_HOME"] = previous_home


def check_connection(_ipa):
    response = gsa.http_client().get(gsa.URL_BAG)
    response.read()
    return "Apple developer sign-in endpoint answered over verified TLS."
