"""Read one Codex account's rate limits through `codex app-server` (JSON-RPC, one JSON message per line)."""
from __future__ import annotations

import json
import os
import select
import subprocess
import time

CLIENT = {"name": "gitkittie-terminal", "title": "GitKittie Terminal", "version": "1"}
TIMEOUT = 10
LARGEST_OUTPUT = 4 * 1024 * 1024


class LimitsUnavailable(Exception):
    """Codex did not return limits. The message is safe to show: it never contains account details."""


class Conversation:
    def __init__(self, process, deadline):
        self.process = process
        self.deadline = deadline
        self.buffer = b""
        self.received = 0

    def send(self, message):
        try:
            self.process.stdin.write(json.dumps(message).encode() + b"\n")
            self.process.stdin.flush()
        except OSError as error:
            raise LimitsUnavailable("Codex stopped before it answered.") from error

    def next_message(self):
        while b"\n" not in self.buffer:
            remaining = self.deadline - time.monotonic()
            if remaining <= 0:
                raise LimitsUnavailable("Codex did not answer in time.")
            ready, _, _ = select.select([self.process.stdout], [], [], remaining)
            if not ready:
                continue
            chunk = os.read(self.process.stdout.fileno(), 65536)
            if not chunk:
                raise LimitsUnavailable("Codex stopped before it answered.")
            self.received += len(chunk)
            if self.received > LARGEST_OUTPUT:
                raise LimitsUnavailable("Codex answered with too much data.")
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        try:
            message = json.loads(line)
        except ValueError:
            return {}
        return message if isinstance(message, dict) else {}

    def request(self, identity, method, params):
        message = {"id": identity, "method": method}
        if params is not None:
            message["params"] = params
        self.send(message)
        while True:
            reply = self.next_message()
            # Notifications and requests from the server carry a method; only our reply carries our id.
            if reply.get("id") != identity or "method" in reply:
                continue
            if "error" in reply:
                raise LimitsUnavailable("Codex could not read the limits for this account.")
            result = reply.get("result")
            if not isinstance(result, dict):
                raise LimitsUnavailable("Codex answered in an unexpected format.")
            return result


def read_limits(executable, folder, timeout=TIMEOUT):
    """The raw `account/rateLimits/read` result for the Codex home `folder`. Raises LimitsUnavailable."""
    environment = {**os.environ, "CODEX_HOME": str(folder)}
    try:
        process = subprocess.Popen([executable, "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, env=environment)
    except OSError as error:
        raise LimitsUnavailable("Codex could not be started.") from error
    try:
        conversation = Conversation(process, time.monotonic() + timeout)
        conversation.request(1, "initialize", {"clientInfo": CLIENT})
        conversation.send({"method": "initialized"})
        return conversation.request(2, "account/rateLimits/read", {"excludeResetCreditDetails": True})
    finally:
        process.kill()
        process.wait()
        for stream in (process.stdin, process.stdout):
            stream.close()


def whole(value, low=0):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or value != value or value < low:
        return None
    return int(value)


def duration_label(minutes, fallback):
    if minutes is None:
        return fallback
    if minutes == 300:
        return "5-hour"
    if minutes == 10080:
        return "Weekly"
    if minutes % 1440 == 0:
        return f"{minutes // 1440}-day"
    if minutes % 60 == 0:
        return f"{minutes // 60}-hour"
    return f"{minutes}-minute"


def window(source, label=None, fallback="Limit"):
    if not isinstance(source, dict):
        return None
    used = whole(source.get("usedPercent"))
    if used is None:
        return None
    minutes = whole(source.get("windowDurationMins"), 1)
    return {"id": None, "label": label or duration_label(minutes, fallback), "used_percent": used, "resets_at": whole(source.get("resetsAt"), 1),
            "window_minutes": minutes}


def plan_name(value):
    if not isinstance(value, str) or value in ("unknown", ""):
        return None
    return " ".join(word.capitalize() for word in value.split("_"))[:40]


def summarize(result):
    """Numbers, window lengths and the plan name from a rate-limits result. Nothing that identifies the account."""
    snapshot = result.get("rateLimits")
    if not isinstance(snapshot, dict):
        raise LimitsUnavailable("Codex answered in an unexpected format.")
    windows = []
    for key in ("primary", "secondary"):
        found = window(snapshot.get(key), fallback=key.capitalize())
        if found:
            found["id"] = key
            windows.append(found)
    buckets = result.get("rateLimitsByLimitId")
    for limit_id, bucket in sorted(buckets.items()) if isinstance(buckets, dict) else ():
        if not isinstance(bucket, dict) or limit_id == snapshot.get("limitId"):
            continue
        name = bucket.get("limitName") if isinstance(bucket.get("limitName"), str) else limit_id
        if not isinstance(name, str) or not name.isprintable():
            continue
        for key in ("primary", "secondary"):
            found = window(bucket.get(key), fallback=key.capitalize())
            if found:
                found["label"] = f"{name[:40]} {found['label']}"
                found["id"] = f"{limit_id}:{key}"
                windows.append(found)
    spend = snapshot.get("individualLimit")
    remaining = whole(spend.get("remainingPercent")) if isinstance(spend, dict) else None
    if remaining is not None:
        windows.append({"id": "individual_limit", "label": "Spend limit", "used_percent": max(0, 100 - remaining),
                        "resets_at": whole(spend.get("resetsAt"), 1), "window_minutes": None})
    credits = snapshot.get("credits")
    summary = {"plan": plan_name(snapshot.get("planType")), "windows": windows,
               "limit_reached": snapshot.get("rateLimitReachedType") is not None}
    if isinstance(credits, dict) and credits.get("hasCredits") is True:
        balance = credits.get("balance")
        summary["credits"] = {"unlimited": credits.get("unlimited") is True,
                              "balance": balance if isinstance(balance, str) and len(balance) <= 20 and balance.isprintable() else None}
    resets = result.get("rateLimitResetCredits")
    summary["resets_available"] = whole(resets.get("availableCount")) if isinstance(resets, dict) else None
    return summary
