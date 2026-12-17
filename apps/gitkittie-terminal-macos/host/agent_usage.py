"""Subscription usage per agent account: Claude Code's recorded limits and Codex's own rate-limit report.

Numbers, window lengths, labels and plan names are produced here, and the e-mail address each account is signed in
as (the report only goes to devices that may see agent usage, and it is the owner's own address, shown so a folder
signed in to the wrong login is visible). Tokens and raw account identifiers are never produced.
"""
from __future__ import annotations

import base64
import json
import shutil
import threading
import time

import agent_launch
import claude_usage
import codex_limits
import usage_history

CODEX_CACHE_SECONDS = 60
CODEX_TIMEOUT = 10
WINDOW_LABELS = {"five_hour": "5-hour", "seven_day": "Weekly"}
# The two limits every account is compared on, whichever agent reports them: the same slot in the same place.
SLOTS = {300: "five_hour", 10080: "weekly"}
FRESH_SECONDS = 30 * 60
PLAN_LENGTH = 40
EMAIL_LENGTH = 254


def account_title(tool, folder_name):
    agent = agent_launch.AGENTS[tool]
    suffix = folder_name.removeprefix(agent.account_folder).replace("-", " ").strip().title()
    return f"{tool.capitalize()} {suffix}" if suffix else tool.capitalize()


def claude_plan(folder, home):
    settings = agent_launch.read_object(home / ".claude.json" if folder.name == ".claude" else folder / ".claude.json")
    account = settings.get("oauthAccount")
    plan = account.get("planDisplayName") if isinstance(account, dict) else None
    # A plan name is a short label; anything else (such as an address) stays on the host.
    if isinstance(plan, str) and plan.strip() and len(plan) <= PLAN_LENGTH and plan.isprintable() and "@" not in plan:
        return plan.strip()
    return None


def valid_email(value):
    if (isinstance(value, str) and "@" in value and len(value) <= EMAIL_LENGTH and value.isprintable()
            and not any(character.isspace() for character in value)):
        return value
    return None


def email(tool, folder, home):
    """The address an account folder is signed in as, or None. Codex keeps it in its ID token's claims."""
    if tool == "claude":
        settings = agent_launch.read_object(home / ".claude.json" if folder.name == ".claude" else folder / ".claude.json")
        account = settings.get("oauthAccount")
        return valid_email(account.get("emailAddress")) if isinstance(account, dict) else None
    tokens = agent_launch.read_object(folder / "auth.json").get("tokens")
    token = tokens.get("id_token") if isinstance(tokens, dict) else None
    parts = token.split(".") if isinstance(token, str) else []
    if len(parts) != 3:
        return None
    try:
        claims = json.loads(base64.urlsafe_b64decode(parts[1] + "=" * (-len(parts[1]) % 4)))
    except ValueError:
        return None
    return valid_email(claims.get("email")) if isinstance(claims, dict) else None


def slot_of(window):
    """five_hour or weekly for the 5-hour and weekly limits of an agent (Codex's primary and secondary included)."""
    if window.get("id") in ("five_hour", "seven_day"):
        return "five_hour" if window["id"] == "five_hour" else "weekly"
    if window.get("id") in ("primary", "secondary"):
        return SLOTS.get(window.get("window_minutes"))
    return None


def claude_window(name, stored, now):
    """One window for the panel. A window that ended since it was recorded reads 0% with its reset time."""
    ended = stored["resets_at"] <= now
    shown = {"id": name, "label": WINDOW_LABELS.get(name, "Spend limit"),
             "used_percent": 0 if ended else stored["used_percentage"],
             "resets_at": stored["resets_at"], "window_minutes": claude_usage.WINDOWS.get(name),
             "reset": ended, "as_of": stored["captured_at"]}
    if name == "spend_limit":
        shown.update({key: stored[key] for key in ("used_usd", "limit_usd", "period") if key in stored})
    return shown


def claude_entry(folder, home, installed, now):
    entry = {"agent": "claude", "account": folder.name, "title": account_title("claude", folder.name),
             "plan": claude_plan(folder, home), "windows": [], "as_of": None, "action": None}
    if agent_launch.signed_in("claude", folder, home) is None:
        return {**entry, "state": "signed_out", "action": "sign_in"}
    snapshot = claude_usage.read_snapshot(folder)
    if snapshot and snapshot["windows"]:
        order = [name for name in ("five_hour", "seven_day", "spend_limit") if name in snapshot["windows"]]
        windows = [claude_window(name, snapshot["windows"][name], now) for name in order]
        return {**entry, "state": "ok", "windows": windows,
                "as_of": max(window["as_of"] for window in windows)}
    if not installed:
        return {**entry, "state": "not_set_up", "action": "set_up"}
    return {**entry, "state": "no_data", "action": "start_session"}


def identity(tool, folder, home):
    """What names the person behind an account folder, for comparing folders only. Never sent to a client."""
    if tool == "claude":
        settings = agent_launch.read_object(home / ".claude.json" if folder.name == ".claude" else folder / ".claude.json")
        account = settings.get("oauthAccount")
        found = account.get("accountUuid") if isinstance(account, dict) else None
    else:
        tokens = agent_launch.read_object(folder / "auth.json").get("tokens")
        found = tokens.get("account_id") if isinstance(tokens, dict) else None
    return found if isinstance(found, str) and found else None


def usage_folders(tool, home):
    """The account folders worth showing usage for: signed in, and not a Default folder that a named one repeats.

    Named accounts are never compared with each other: two of them may legitimately share an identity.
    """
    agent = agent_launch.AGENTS[tool]
    folders = [folder for folder in agent_launch.account_folders(agent, home)
               if agent_launch.signed_in(tool, folder, home) is not None]
    named = {identity(tool, folder, home) for folder in folders if folder.name != agent.account_folder}
    named.discard(None)
    return [folder for folder in folders
            if folder.name != agent.account_folder or identity(tool, folder, home) not in named]


def identified(tool, folders, home, entries):
    """Add each entry's e-mail address, and the title of another shown account of the same login (`same_login_as`).

    Two folders of one agent signed in as the same person usually means one was meant to be someone else. The
    identifier compared stays here; the client only gets the address and the other account's title.
    """
    keys = [identity(tool, folder, home) for folder in folders]
    shared = sorted({key for key in keys if key is not None and keys.count(key) > 1})
    for index, (folder, entry) in enumerate(zip(folders, entries)):
        entry["email"] = email(tool, folder, home)
        # A label for accounts that share one quota, never the identifier itself.
        entry["quota_group"] = f"{tool}-shared-{shared.index(keys[index]) + 1}" if keys[index] in shared else None
        entry["same_login_as"] = next((entries[other]["title"] for other, key in enumerate(keys)
                                       if other != index and key is not None and key == keys[index]), None)
    return entries


def remaining(entry, now):
    """{slot: percent left} of an account's two main limits, and whether every reading is fresh.

    A limit that ended since it was read is back at 100% (the reset is certain); anything else counts as fresh while
    its reading is under FRESH_SECONDS old. An account that reports a limit as reached has nothing left.
    """
    left, fresh = {}, True
    for window in entry["windows"]:
        slot = window.get("slot")
        if slot is None:
            continue
        if window.get("reset") or (window.get("resets_at") or now + 1) <= now:
            left[slot] = 100.0
            continue
        left[slot] = max(0.0, 100.0 - window["used_percent"])
        fresh = fresh and now - (window.get("as_of") or 0) <= FRESH_SECONDS
    if entry.get("limit_reached"):
        left = {slot: 0.0 for slot in left} or {"five_hour": 0.0}
    return left, fresh


def recommend(entries, excluded=(), now=None):
    """Mark the account to start the next session on, per agent: `use_next` {reason} on the winner.

    Only accounts with fresh readings compete, hidden ones (`excluded`, as "agent/account") do not, and accounts
    signed in as the same person are one candidate (they share a quota). Candidates are ranked on the tightest of
    their two limits, then on their total headroom. Nothing is marked unless at least two candidates compete.
    """
    now = int(now if now is not None else time.time())
    for entry in entries:
        entry.pop("use_next", None)
    for agent in {entry["agent"] for entry in entries}:
        groups = {}
        for entry in entries:
            if entry["agent"] != agent or entry["state"] != "ok" or f"{agent}/{entry['account']}" in excluded:
                continue
            left, fresh = remaining(entry, now)
            if not left or not fresh:
                continue
            key = entry.get("quota_group") or f"own:{entry['account']}"
            candidate = (min(left.values()), sum(left.values()), entry, left)
            if key not in groups or candidate[:2] > groups[key][:2]:
                groups[key] = candidate
        if len(groups) < 2:
            continue
        ranked = sorted(groups.values(), key=lambda found: (-found[0], -found[1], found[2]["title"]))
        best, runner = ranked[0], ranked[1]
        if best[0] <= 0:
            continue
        shared = [slot for slot in best[3] if slot in runner[3]]
        if shared and all(best[3][slot] > runner[3][slot] for slot in shared) and len(shared) > 1:
            reason = "more room in both windows"
        else:
            slot = min(best[3], key=best[3].get)
            label = "5-hour" if slot == "five_hour" else "Weekly"
            reason = f"most room left, {int(best[0])}% in the {label} window"
        best[2]["use_next"] = {"reason": reason}


class AgentUsage:
    def __init__(self, status_line_installed, timeout=CODEX_TIMEOUT, cache_seconds=CODEX_CACHE_SECONDS, history=None):
        # status_line_installed(folder) -> bool, from Agent Setup, so the two cannot disagree.
        self.status_line_installed = status_line_installed
        self.timeout = timeout
        self.cache_seconds = cache_seconds
        self.lock = threading.Lock()
        self.codex = {}
        # usage_history.UsageHistory, or None: without it there are no forecasts.
        self.history = history

    def codex_entry(self, executable, folder, home, now):
        entry = {"agent": "codex", "account": folder.name, "title": account_title("codex", folder.name),
                 "plan": None, "windows": [], "as_of": None, "action": None}
        if agent_launch.signed_in("codex", folder, home) is None:
            return {**entry, "state": "signed_out", "action": "sign_in"}
        cached = self.codex.get(folder.name)
        if cached and time.monotonic() - cached[0] < self.cache_seconds:
            return {**entry, **cached[1]}
        try:
            summary = codex_limits.summarize(codex_limits.read_limits(executable, folder, self.timeout))
        except codex_limits.LimitsUnavailable as error:
            # Failures are cached too, so a broken account is not retried on every refresh.
            found = {"state": "unavailable", "message": str(error), "action": "sign_in"}
        else:
            windows = [{**window, "reset": False, "as_of": int(now)} for window in summary["windows"]]
            found = {"state": "ok" if windows else "no_data", "plan": summary["plan"], "windows": windows,
                     "as_of": int(now) if windows else None, "limit_reached": summary["limit_reached"],
                     "resets_available": summary["resets_available"]}
            if "credits" in summary:
                found["credits"] = summary["credits"]
        self.codex[folder.name] = (time.monotonic(), found)
        return {**entry, **found}

    def remember_and_forecast(self, entries, now):
        """Store this report's readings, then add `forecast` to accounts whose recent readings allow one."""
        if self.history is None:
            return
        for entry in entries:
            if entry["state"] != "ok":
                continue
            account = f"{entry['agent']}/{entry['account']}"
            soonest = None
            for window in entry["windows"]:
                slot, resets = window.get("slot"), window.get("resets_at")
                if slot is None or window.get("reset") or resets is None or resets <= now or window.get("as_of") is None:
                    continue
                try:
                    self.history.record(account, slot, window["as_of"], window["used_percent"], resets, now)
                    exhausts = usage_history.exhaustion(self.history.samples(account, slot, resets), now, resets)
                except Exception:
                    # Usage keeps working without its history; the forecast is simply left out.
                    continue
                if exhausts is not None and (soonest is None or exhausts < soonest["exhausts_at"]):
                    soonest = {"window": slot, "label": window["label"], "exhausts_at": exhausts}
            if soonest:
                entry["forecast"] = soonest

    def report(self, search_path, home, now=None, excluded=()):
        """The usage of every Claude and Codex account folder on this host."""
        now = int(now if now is not None else time.time())
        folders = usage_folders("claude", home)
        entries = identified("claude", folders, home, [claude_entry(folder, home, self.status_line_installed(folder), now)
                                                       for folder in folders])
        codex = shutil.which("codex", path=search_path)
        if codex:
            folders = usage_folders("codex", home)
            # One Codex process at a time, so refreshes from several devices never pile up.
            with self.lock:
                entries += identified("codex", folders, home,
                                      [self.codex_entry(codex, folder, home, now) for folder in folders])
        for entry in entries:
            for window in entry["windows"]:
                window["slot"] = slot_of(window)
        self.remember_and_forecast(entries, now)
        recommend(entries, excluded, now)
        return entries
