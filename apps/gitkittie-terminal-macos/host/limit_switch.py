"""Switching an agent session to a fallback subscription when its own limit runs out.

This module holds the parts that need no tmux and no network: recognising an agent's limit-reached message on its
screen, matching it with the recorded usage, validating and storing the per-account fallback settings, choosing
the account to continue on, and keeping the history that stops the host from switching back and forth.

The phrases were read from the installed programs (Claude Code 2.1.337, Codex), read-only:

* Claude Code: "You've hit your session limit · resets 3pm (Europe/Amsterdam)", "You've hit your weekly limit ·
  resets Dec 10 at 9am", "You've hit your Opus limit" (also Sonnet, Fable), and the older "5-hour limit reached ∙
  resets 3pm", "Weekly limit reached ∙ resets Oct 9 at 10am", "Claude usage limit reached. Your limit will reset at
  3pm". "Usage limit reached · set to continue automatically" is the same limit with Claude's own auto-continue on.
  "You've hit your monthly spend limit" is a spend cap, not a subscription window, and is not matched.
* Codex: "You've hit your usage limit. Upgrade to Pro (...), visit https://chatgpt.com/settings/usage to purchase
  more credits or try again at 3:42 PM.", "You've hit your usage limit for <model>. Switch to another model now, or
  try again at ...", "You've reached your usage limit. Increase your limits to continue using codex." Codex does
  not name the window, so it comes from the recorded usage.
"""
from __future__ import annotations

import json
import re
import sqlite3
import time

import agent_launch
import agent_mode

MODES = ("off", "ask", "automatic")
TRIGGERS = ("weekly", "five_hour", "both")
MAX_FALLBACKS = 8
# What an account's reading must show to count as the limit having been reached.
EXHAUSTED_PERCENT = 99.0
FRESH_SECONDS = 30 * 60
# The newest lines read for the message, and how many lines may follow it before the prompt (wrapped text).
SCREEN_LINES = 40
TRAILING_LINES = 4
# Never switch the same session more often than this, nor more than MAX_SWITCHES times in HISTORY_SECONDS.
COOLDOWN_SECONDS = 600
MAX_SWITCHES = 3
HISTORY_SECONDS = 24 * 3600
# A "Not now" holds for the rest of the window, or this long when the reset time is unknown.
DISMISS_SECONDS = 6 * 3600
# A fresh switch is shown on the new session this long.
RECENT_SWITCH_SECONDS = 30 * 60

APOSTROPHE = "['’]"
CLAUDE_NAMED = re.compile(
    rf"You{APOSTROPHE}ve hit your (?P<name>session|5-hour|five-hour|weekly|Opus|Sonnet|Fable|Haiku) limit", re.I)
CLAUDE_OLD = re.compile(
    r"(?P<name>5-hour|Weekly|Opus weekly|Sonnet weekly|Session) limit reached", re.I)
CLAUDE_GENERIC = re.compile(r"(?:Claude )?usage limit reached", re.I)
CODEX_MESSAGE = re.compile(
    rf"You{APOSTROPHE}ve (?:hit|reached) your usage limit", re.I)
RESETS = re.compile(r"(?:\bresets?\s+(?:at\s+)?|will reset at\s+|try again at\s+)(?P<when>[^\n]+?)\s*$", re.I)
RULE = re.compile(r"^[╭╰]?[─━═]{4,}")
COMPOSER_LINE = re.compile(r"^[❯›>](?:\s|$)")
DECORATION = re.compile(r"^[\s│┃⎿●■✳✻·*\-•]+")
MAX_TEXT = 120


def slot_of_name(name):
    """five_hour for the session / 5-hour limit, weekly for the weekly and per-model weekly limits."""
    lowered = name.lower()
    return "five_hour" if lowered in ("session", "5-hour", "five-hour") else "weekly"


def clean(line):
    return DECORATION.sub("", agent_mode.plain(line)).strip()


def composer_start(agent, lines):
    """Where the prompt box and its footer begin: everything from there on is not conversation.

    Earlier prompts are echoed with the same ">" marks, so the box is found from the bottom: Claude Code draws it
    between two rules (the top one is the second rule from the end), Codex's composer is its last "›" line.
    """
    if agent == "claude":
        rules = [index for index, line in enumerate(lines) if RULE.match(line)]
        if len(rules) >= 2:
            return rules[-2]
    marks = [index for index, line in enumerate(lines) if COMPOSER_LINE.match(line)]
    return marks[-1] if marks else len(lines)


def detect(agent, raw):
    """The limit-reached message at the bottom of an agent's screen, or None.

    Returns {"window": "weekly" | "five_hour" | None, "label": "weekly limit", "resets_text": str | None}. The message
    only counts while it is the last thing in the conversation: at most a few wrapped lines may follow it before the
    prompt box. A message that scrolled up behind newer output is history, not the state of the session.
    """
    if agent not in ("claude", "codex") or not isinstance(raw, str):
        return None
    lines = [clean(line) for line in raw.splitlines()][-SCREEN_LINES:]
    lines = [line for line in lines if line]
    cut = composer_start(agent, lines)
    for index in range(cut - 1, -1, -1):
        line = lines[index]
        found = None
        if agent == "claude":
            if (match := CLAUDE_NAMED.search(line)):
                found = (slot_of_name(match["name"]), f"{match['name'].lower()} limit")
            elif (match := CLAUDE_OLD.search(line)):
                found = (slot_of_name(match["name"].split()[0]), f"{match['name'].lower()} limit")
            elif CLAUDE_GENERIC.search(line):
                found = (None, "usage limit")
        elif CODEX_MESSAGE.search(line):
            found = (None, "usage limit")
        if found is None:
            continue
        following = lines[index + 1:cut]
        if len(following) > TRAILING_LINES:
            return None
        text = " ".join([line, *following])
        resets = RESETS.search(line) or RESETS.search(text)
        when = resets["when"].strip(" .") if resets else None
        return {"window": found[0], "label": found[1], "resets_text": when[:MAX_TEXT] if when else None}
    return None


PLACEHOLDER = re.compile(r"^Try \"|^Ask Codex to do anything", re.I)


def composer_has_draft(agent, raw):
    """True when something is typed in the prompt box, or when the box cannot be found (then nothing is touched)."""
    if agent not in ("claude", "codex") or not isinstance(raw, str):
        return True
    lines = [agent_mode.plain(line).rstrip() for line in raw.splitlines()][-SCREEN_LINES:]
    if agent == "claude":
        rules = [index for index, line in enumerate(lines) if RULE.match(clean(line))]
        if len(rules) < 2:
            return True
        body = lines[rules[-2] + 1:rules[-1]]
        text = " ".join(line.strip().strip("│┃").strip() for line in body).strip()
        text = re.sub(r"^[❯>]\s*", "", text)
    else:
        marks = [index for index, line in enumerate(lines) if COMPOSER_LINE.match(line.strip())]
        if not marks:
            return True
        text = re.sub(r"^[›>]\s*", "", lines[marks[-1]].strip())
    return bool(text) and not PLACEHOLDER.match(text)


def exhausted_slots(entry, now):
    """{slot: resets_at} of an account's limits that its readings show as used up and not yet reset."""
    found = {}
    if not entry:
        return found
    for window in entry.get("windows", []):
        slot = window.get("slot")
        if slot is None or window.get("reset") or (window.get("resets_at") or now + 1) <= now:
            continue
        if window.get("used_percent", 0) >= EXHAUSTED_PERCENT:
            found[slot] = window.get("resets_at")
    if entry.get("limit_reached") and not found:
        found = {slot: window.get("resets_at") for window in entry.get("windows", [])
                 if (slot := window.get("slot")) and not window.get("reset")} or {"five_hour": None}
    return found


def corroborate(hit, entry, now):
    """Match the screen's message with the account's recorded usage.

    Returns the message with `window`, `windows` (every slot the readings show as used up), `resets_at` and
    `corroborated`, or None when the recorded window has already reset (the message is old). A message that names
    its window but has no reading behind it stays, with `corroborated` False: the host shows it, never acts on it.
    """
    used_up = exhausted_slots(entry, now)
    window = hit["window"]
    if window is not None and entry:
        for item in entry.get("windows", []):
            if item.get("slot") == window and (item.get("reset") or (item.get("resets_at") or now + 1) <= now):
                return None
    if window is None and used_up:
        window = "weekly" if "weekly" in used_up else "five_hour"
    resets_at = used_up.get(window) if window else None
    if window and window not in used_up:
        resets_at = next((item.get("resets_at") for item in (entry or {}).get("windows", [])
                          if item.get("slot") == window and (item.get("resets_at") or 0) > now), None)
    return {**hit, "window": window, "windows": sorted(used_up), "resets_at": resets_at,
            "corroborated": bool(used_up) and (window is None or window in used_up)}


def trigger_matches(trigger, hit):
    wanted = {"weekly": {"weekly"}, "five_hour": {"five_hour"}, "both": {"weekly", "five_hour"}}.get(trigger, set())
    reached = set(hit.get("windows") or ([hit["window"]] if hit.get("window") else []))
    return bool(wanted & reached)


def account_key(tool, account):
    return f"{tool}/{account}"


def split_key(key):
    tool, _, account = key.partition("/")
    return tool, account


def known_accounts(home):
    """{"claude/.claude-work", ...} of every signed-in account folder of every agent on this host."""
    return {account_key(tool, item["id"]) for tool in ("claude", "codex") for item in agent_launch.accounts(tool, home)}


def validate(settings, home):
    """The settings map, checked, as {account key: {mode, trigger, to}}. Raises ValueError when anything is off.

    Every key and every fallback is a signed-in account folder of one agent, a fallback list never names its own
    account twice or an account of another agent, and an account with mode off keeps no list at all.
    """
    if not isinstance(settings, dict) or len(settings) > 64:
        raise ValueError("Invalid fallback settings.")
    accounts = known_accounts(home)
    checked = {}
    for key, value in settings.items():
        if not isinstance(key, str) or key not in accounts or not isinstance(value, dict) \
                or not set(value) <= {"mode", "trigger", "to"}:
            raise ValueError("Invalid fallback settings.")
        mode, trigger, targets = value.get("mode", "off"), value.get("trigger", "weekly"), value.get("to", [])
        if mode not in MODES or trigger not in TRIGGERS or not isinstance(targets, list) \
                or len(targets) > MAX_FALLBACKS or not all(isinstance(item, str) for item in targets):
            raise ValueError("Invalid fallback settings.")
        tool, account = split_key(key)
        names = []
        for target in targets:
            if target == account or target in names or account_key(tool, target) not in accounts:
                raise ValueError("A fallback must be another signed-in account of the same agent, listed once.")
            names.append(target)
        if mode != "off" and not names:
            raise ValueError("Choose at least one fallback account, or turn the fallback off.")
        if mode != "off":
            checked[key] = {"mode": mode, "trigger": trigger, "to": names}
    return checked


class Store:
    """The fallback settings (one JSON value in host_settings) and the history of switches (one small table)."""

    def __init__(self, db):
        self.db = db
        with db:
            db.execute("""CREATE TABLE IF NOT EXISTS host_settings (
                singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
                auto_restore INTEGER NOT NULL DEFAULT 0, auto_restore_boot TEXT)""")
            if "account_fallbacks" not in {column[1] for column in db.execute("PRAGMA table_info(host_settings)")}:
                db.execute("ALTER TABLE host_settings ADD COLUMN account_fallbacks TEXT")
            db.execute("""CREATE TABLE IF NOT EXISTS account_switches (
                lineage TEXT NOT NULL, at INTEGER NOT NULL, kind TEXT NOT NULL,
                from_account TEXT NOT NULL, to_account TEXT, window TEXT, resets_at INTEGER, message TEXT)""")
            db.execute("""CREATE TABLE IF NOT EXISTS pending_account_switches (
                lineage TEXT PRIMARY KEY, tool TEXT NOT NULL, to_account TEXT NOT NULL, queued_at INTEGER NOT NULL)""")
            db.execute("CREATE INDEX IF NOT EXISTS account_switch_lineage ON account_switches(lineage, at)")

    def settings(self):
        try:
            row = self.db.execute("SELECT account_fallbacks FROM host_settings WHERE singleton = 1").fetchone()
            value = json.loads(row[0]) if row and row[0] else {}
        except (sqlite3.Error, ValueError):
            return {}
        return value if isinstance(value, dict) else {}

    def replace(self, settings):
        with self.db:
            self.db.execute("INSERT OR IGNORE INTO host_settings(singleton) VALUES (1)")
            self.db.execute("UPDATE host_settings SET account_fallbacks = ? WHERE singleton = 1",
                            (json.dumps(settings, sort_keys=True) if settings else None,))

    # ---- Switches a user queued while the agent was working (one per session lineage) ------------------------

    def pending(self, lineage):
        row = self.db.execute("SELECT tool, to_account, queued_at FROM pending_account_switches WHERE lineage = ?",
                              (lineage,)).fetchone()
        return dict(zip(("tool", "to", "queued_at"), row)) if row else None

    def all_pending(self):
        return {row[0]: {"tool": row[1], "to": row[2], "queued_at": row[3]} for row in self.db.execute(
            "SELECT lineage, tool, to_account, queued_at FROM pending_account_switches")}

    def set_pending(self, lineage, tool, to_account, at):
        with self.db:
            self.db.execute("INSERT OR REPLACE INTO pending_account_switches(lineage, tool, to_account, queued_at) "
                            "VALUES (?, ?, ?, ?)", (lineage, tool, to_account, int(at)))

    def clear_pending(self, lineage):
        with self.db:
            return self.db.execute("DELETE FROM pending_account_switches WHERE lineage = ?", (lineage,)).rowcount > 0

    def active(self):
        """True when any account has a fallback that is not off."""
        return any(item.get("mode") in ("ask", "automatic") for item in self.settings().values())

    def record(self, lineage, kind, from_account, to_account=None, window=None, resets_at=None, message=None, at=None):
        with self.db:
            self.db.execute("""INSERT INTO account_switches(lineage, at, kind, from_account, to_account, window, resets_at, message)
                               VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
                            (lineage, int(at if at is not None else time.time()), kind, from_account, to_account,
                             window, resets_at, message))
            self.db.execute("DELETE FROM account_switches WHERE at < ?", (int(time.time()) - 30 * 86400,))

    def history(self, lineage, now, kinds=("switch", "failed")):
        marks = ",".join("?" for _ in kinds)
        rows = self.db.execute(
            f"SELECT at, kind, from_account, to_account, window, resets_at, message FROM account_switches "
            f"WHERE lineage = ? AND at >= ? AND kind IN ({marks}) ORDER BY at", (lineage, int(now) - HISTORY_SECONDS, *kinds)).fetchall()
        return [dict(zip(("at", "kind", "from", "to", "window", "resets_at", "message"), row)) for row in rows]

    def dismissed(self, lineage, account, now):
        """True while a "Not now" for this account still holds: until the limit resets, or for a few hours."""
        row = self.db.execute(
            "SELECT at, resets_at FROM account_switches WHERE lineage = ? AND kind = 'dismiss' AND from_account = ? "
            "ORDER BY at DESC LIMIT 1", (lineage, account)).fetchone()
        if row is None:
            return False
        at, resets_at = row
        return now < (resets_at if resets_at and resets_at > at else at + DISMISS_SECONDS)

    def recent_switch(self, lineage, now):
        rows = self.history(lineage, now, kinds=("switch",))
        return rows[-1] if rows and now - rows[-1]["at"] <= RECENT_SWITCH_SECONDS else None


def room(entry, now):
    """True/False when the readings say an account has room in both limits, None when they say nothing."""
    if not entry or entry.get("state") not in ("ok", None):
        return None
    if exhausted_slots(entry, now):
        return False
    return True if entry.get("windows") else None


def choose(key, setting, entries, now, history):
    """The account to continue on: (account folder name, None), or (None, why not).

    Candidates are tried in the listed order. One is skipped when its readings show a limit used up, when it signs in
    as the same person as the exhausted account (they share one quota), or when this session already used it in
    the last day and nothing shows it has recovered. Cooldown and the cap on switches come first.
    """
    tool, account = split_key(key)
    by_key = {account_key(item["agent"], item["account"]): item for item in entries}
    source = by_key.get(key) or {}
    if history and now - history[-1]["at"] < COOLDOWN_SECONDS:
        return None, "A switch just happened for this session; waiting before trying again."
    if len([item for item in history if item["kind"] == "switch"]) >= MAX_SWITCHES:
        return None, "This session already switched accounts several times today."
    tried = {item["from"] for item in history} | {item["to"] for item in history if item["to"]}
    skipped = []
    for candidate in setting.get("to", []):
        entry = by_key.get(account_key(tool, candidate))
        if entry is not None and entry.get("state") == "signed_out":
            skipped.append(candidate)
            continue
        if source.get("quota_group") and entry is not None and entry.get("quota_group") == source["quota_group"]:
            skipped.append(candidate)
            continue
        state = room(entry, now)
        if state is False or (candidate in tried and state is not True):
            skipped.append(candidate)
            continue
        return candidate, None
    return None, ("Every fallback account has reached its limit too." if skipped else "No fallback account is set.")


# Claude Code's two screens when a conversation from another account is resumed: the question, then a confirmation
# whose default is "Go Back". Each pairs its headline with the option that continues on the signed-in account.
OWNERSHIP_SCREENS = (
    (re.compile(r"^This session belongs to another account$"), re.compile(r"^Copy to \S.* and continue$")),
    (re.compile(r"^Copy this session to \S.*\?$"), re.compile(r"^Continue$")),
)
OPTION = re.compile(r"^(❯\s*)?(\S.*)$")


def ownership_keys(raw):
    """The keys that answer Claude Code's ownership question, or its confirmation, by continuing; None otherwise.

    After a switch Claude Code finds a conversation that another account started and asks what to do: exit,
    change login, or copy it to the signed-in account and continue; then it asks to confirm the copy. The person
    asked for the switch, so continuing is the answer to both. Returns e.g. ["Down", "Down", "Enter"] for the
    screen shown now. Send them one by one: Claude Code drops arrow keys that arrive together.
    """
    lines = [agent_mode.plain(line).strip() for line in raw.splitlines()]
    found = [(index, target) for index, line in enumerate(lines)
             for headline, target in OWNERSHIP_SCREENS if headline.match(line)]
    if not found:
        return None
    start, target = max(found, key=lambda item: item[0])
    # The menu is the block of lines around the selected one ("❯ …"), before "enter to confirm".
    end = next((index for index in range(start + 1, len(lines)) if lines[index].startswith("enter to confirm")),
               len(lines))
    marker = next((index for index in range(start + 1, end) if lines[index].startswith("❯")), None)
    if marker is None:
        return None
    first = marker
    while first - 1 > start and lines[first - 1]:
        first -= 1
    last = marker
    while last + 1 < end and lines[last + 1]:
        last += 1
    options = [OPTION.match(line)[2].strip() for line in lines[first:last + 1]]
    selected = marker - first
    wanted = next((index for index, text in enumerate(options) if target.match(text)), None)
    if wanted is None:
        return None
    steps = wanted - selected
    return ["Down"] * steps + ["Up"] * -steps + ["Enter"]
