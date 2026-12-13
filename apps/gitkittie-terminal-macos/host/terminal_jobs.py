"""Submit and recover an approved GitKittie Terminal job."""

import argparse
import base64
import hashlib
import json
import os
import ssl
import sys
import tempfile
import time
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, HTTPSHandler, Request, build_opener
from uuid import UUID


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class Client:
    def __init__(self, address, token, ca_file=None):
        url = urlsplit(address)
        if (not url.hostname or url.username is not None or url.query or url.fragment
                or not (url.scheme == "https" or (url.scheme == "http" and url.hostname in ("127.0.0.1", "localhost")))):
            raise ValueError("Use the private HTTPS host address or a local loopback address.")
        self.address = address.rstrip("/")
        self.headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
        context = ssl.create_default_context(cafile=ca_file) if ca_file else None
        self.opener = build_opener(NoRedirect(), HTTPSHandler(context=context))

    def request(self, route, data=None, *, raw=False):
        payload = json.dumps(data).encode() if data is not None else None
        with self.opener.open(Request(self.address + "/v1/" + route, data=payload, headers=self.headers), timeout=15) as result:
            return result.read() if raw else json.load(result)


def write_receipt(path: Path, receipt: dict):
    descriptor, name = tempfile.mkstemp(prefix=".terminal-receipt-", dir=path.parent)
    temporary = Path(name)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as output:
            json.dump(receipt, output, indent=2)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        try:
            os.link(temporary, path)
        except FileExistsError:
            try:
                previous = json.loads(path.read_text(encoding="utf-8"))
            except ValueError:
                raise ValueError("The existing receipt is unreadable. Use another receipt path.") from None
            if previous != receipt:
                raise ValueError("The receipt path already belongs to a different job.")
    finally:
        temporary.unlink()


def cli():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True)
    parser.add_argument("--token-file", type=Path, required=True, help="Private file containing only the device token")
    parser.add_argument("--ca-file", type=Path, help="Trusted PEM for a privately signed HTTPS host")
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("profiles")
    submit = commands.add_parser("submit")
    submit.add_argument("--request", type=UUID, required=True, help="Reuse this UUID if the acknowledgement was lost")
    submit.add_argument("--project", required=True)
    submit.add_argument("--profile", required=True)
    submit.add_argument("--revision", required=True)
    submit.add_argument("--parent", required=True)
    submit.add_argument("--snapshot", type=Path)
    submit.add_argument("--task-file", type=Path, help="UTF-8 task instructions for an agent profile")
    submit.add_argument("--receipt", type=Path, help="Save the host and job ID alongside the parent session")
    for action in ("inspect", "wait", "cancel", "artifact"):
        command = commands.add_parser(action)
        command.add_argument("job", type=UUID)
        if action == "artifact":
            command.add_argument("output", type=Path)
        if action == "wait":
            command.add_argument("--timeout", type=float, default=300)
    args = parser.parse_args()
    try:
        client = Client(args.host, args.token_file.read_text().strip(), args.ca_file)
        if args.action == "profiles":
            response = client.request("job-profiles")
        elif args.action == "submit":
            request = {"request_id": str(args.request), "project": args.project, "profile": args.profile,
                       "revision": args.revision, "parent": args.parent}
            if args.task_file:
                request["task"] = args.task_file.read_bytes().decode("utf-8")
            if args.snapshot:
                patch = args.snapshot.read_bytes()
                request.update(snapshot=base64.b64encode(patch).decode(), snapshot_sha256=hashlib.sha256(patch).hexdigest())
            response = client.request("jobs", request)
            if args.receipt:
                receipt = {"host": client.address, "job": response["id"], "parent": response["parent"],
                           "revision": response["revision"], "snapshot_digest": response["snapshot_digest"]}
                write_receipt(args.receipt, receipt)
        else:
            route = f"jobs/{args.job.hex}"
            if args.action == "artifact":
                patch = client.request(route + "/artifact", raw=True)
                with args.output.open("xb") as output:
                    output.write(patch)
                return 0
            if args.action == "cancel":
                response = client.request(route + "/cancel", {})
            else:
                response = client.request(route)
                if args.action == "wait":
                    deadline = time.monotonic() + args.timeout
                    while response["state"] in ("queued", "running") and time.monotonic() < deadline:
                        time.sleep(1)
                        response = client.request(route)
        print(json.dumps(response, indent=2))
        if args.action == "wait":
            return 0 if response["state"] == "succeeded" else 1
        return 0
    except HTTPError as error:
        print(error.read(1024).decode(errors="replace"), file=sys.stderr)
    except (ValueError, OSError, URLError) as error:
        print(str(error), file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(cli())
