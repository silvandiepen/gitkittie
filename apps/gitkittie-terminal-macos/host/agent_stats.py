"""Token and cost statistics per agent session, read from the agents' own transcript files.

Claude Code writes `<account folder>/projects/<project>/<session>.jsonl` (subagents in a `subagents` folder below the
session) and Codex writes `<account folder>/sessions/YYYY/MM/DD/rollout-*.jsonl`. Those files outlive a killed tmux
session, so ended sessions stay countable. The files are read once, incrementally: SQLite remembers per file how far
it was read, and only new complete lines are parsed. What is stored is counts, times, model ids, the project folder and
the transcript path, never conversation text and never an e-mail address.

Cost is an estimate of what the same tokens would cost at API list prices. Nothing is billed per token on a
subscription. A model without a known price has no cost (`None`), never a guess.
"""
from __future__ import annotations

import json
import os
import sqlite3
import threading
import time
from contextlib import closing
from datetime import datetime, timedelta
from pathlib import Path

import agent_launch
import agent_usage

MAX_LINE = 2 * 1024 * 1024
MAX_DAYS = 365
DEFAULT_DAYS = 30
# One request parses at most this long before it serves what is ready; the next request continues.
DEFAULT_BUDGET = 6.0
# Message ids remembered per file, to skip a record repeated across two reads.
RECENT_IDS = 64
PRICES_VERSION = "2026-12-14"
CACHE_WRITE_5M = 1.25
CACHE_WRITE_1H = 2.0
CACHE_READ = 0.1

# USD per million tokens: (input, output, cache read or None for 0.1x input). Matched by the longest id prefix, so a
# date suffix or "[1m]" is ignored. Add OpenAI models here; a model that is not here has no cost.
PRICES = {
    "claude-fable-5-2": (8, 40, 0.20),
    "claude-fable-5-1": (10, 50, None),
    "claude-fable-5": (10, 50, None),
    "claude-opus-5-5": (4, 20, 0.20),
    "claude-opus-5": (5, 25, None),
    "claude-opus-4-8": (5, 25, None),
    "claude-opus-4-7": (5, 25, None),
    "claude-opus-4-6": (5, 25, None),
    "claude-opus-4-5": (5, 25, None),
    "claude-opus-4-1": (15, 75, None),
    "claude-opus-4": (15, 75, None),
    "claude-sonnet-5-5": (2, 10, 0.10),
    "claude-sonnet-5": (2, 10, None),
    "claude-sonnet-4-6": (3, 15, None),
    "claude-sonnet-4-5": (3, 15, None),
    "claude-sonnet-4": (3, 15, None),
    "claude-haiku-5-5": (0.10, 0.50, None),
    "claude-haiku-4-5": (1, 5, None),
}

MARKERS = {"claude": (b'"usage"',), "codex": (b'"token_count"', b'"turn_context"', b'"session_meta"')}
COLUMNS = ("input", "output", "cache_read", "cache_write_5m", "cache_write_1h", "reasoning")


def price_of(model):
    """(input, output, cache read) per million tokens for a model id, or None when the price is unknown."""
    if not isinstance(model, str):
        return None
    name = model.lower()
    best = max((key for key in PRICES if name.startswith(key)), key=len, default=None)
    if best is None:
        return None
    # Only a date or a context suffix may follow the listed id: "claude-opus-4-9" is another model, not Opus 4.
    rest = name[len(best):]
    if rest and not (rest[0] == "[" or (rest[0] == "-" and (not rest[1:2].isdigit() or len(rest[1:].split("-")[0]) >= 6))):
        return None
    price = PRICES[best]
    return price[0], price[1], price[2] if price[2] is not None else price[0] * CACHE_READ


def cost_of(model, tokens):
    """Estimated USD for a dict of token columns, or None when the model's price is unknown."""
    price = price_of(model)
    if price is None:
        return None
    rate_in, rate_out, rate_read = price
    return (tokens["input"] * rate_in + tokens["output"] * rate_out + tokens["cache_read"] * rate_read
            + tokens["cache_write_5m"] * rate_in * CACHE_WRITE_5M
            + tokens["cache_write_1h"] * rate_in * CACHE_WRITE_1H) / 1_000_000


def whole(value):
    return value if isinstance(value, int) and not isinstance(value, bool) and value >= 0 else 0


def local_day(stamp):
    return datetime.fromtimestamp(stamp).strftime("%Y-%m-%d")


def parse_time(value):
    if not isinstance(value, str):
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


class Accumulator:
    """Token sums per (session, day, model, sidechain) for the records of one read of one file."""

    def __init__(self):
        self.rows = {}

    def add(self, session, stamp, model, sidechain, tokens, cwd):
        key = (session, local_day(stamp), model, 1 if sidechain else 0)
        row = self.rows.setdefault(key, {**{column: 0 for column in COLUMNS}, "requests": 0, "first": stamp,
                                         "last": stamp, "cwd": None})
        for column in COLUMNS:
            row[column] += tokens.get(column, 0)
        row["requests"] += 1
        row["first"] = min(row["first"], stamp)
        row["last"] = max(row["last"], stamp)
        if cwd:
            row["cwd"] = cwd


def claude_tokens(usage):
    detail = usage.get("cache_creation") if isinstance(usage.get("cache_creation"), dict) else {}
    created = whole(usage.get("cache_creation_input_tokens"))
    one_hour = min(whole(detail.get("ephemeral_1h_input_tokens")), created)
    return {"input": whole(usage.get("input_tokens")), "output": whole(usage.get("output_tokens")),
            "cache_read": whole(usage.get("cache_read_input_tokens")),
            "cache_write_1h": one_hour, "cache_write_5m": created - one_hour, "reasoning": 0}


class ClaudeReader:
    """Reads Claude Code records. Several records carry one API response (one per content block, all with the same
    usage); a response counts once, keyed by its message id."""

    def __init__(self, state, session_hint):
        self.state = state
        self.session_hint = session_hint
        self.recent = list(state.get("recent", []))
        self.pending = {}

    def feed(self, record):
        if record.get("type") != "assistant" or not isinstance(record.get("message"), dict):
            return
        message = record["message"]
        usage, model = message.get("usage"), message.get("model")
        stamp = parse_time(record.get("timestamp"))
        if not isinstance(usage, dict) or not isinstance(model, str) or stamp is None or model.startswith("<"):
            return
        identity = message.get("id") or record.get("requestId") or record.get("uuid")
        tokens = claude_tokens(usage)
        if identity in self.recent:
            return
        session = record.get("sessionId") if isinstance(record.get("sessionId"), str) else self.session_hint
        entry = {"session": session, "stamp": stamp, "model": model, "sidechain": bool(record.get("isSidechain")),
                 "tokens": tokens, "cwd": record.get("cwd") if isinstance(record.get("cwd"), str) else None}
        if identity is None:
            self.pending[object()] = entry
            return
        held = self.pending.get(identity)
        if held is not None:
            # A streamed response repeats its usage as it grows: keep the largest of each count.
            held["tokens"] = {column: max(held["tokens"][column], tokens[column]) for column in COLUMNS}
            return
        self.pending[identity] = entry

    def finish(self, accumulator):
        for identity, entry in self.pending.items():
            accumulator.add(entry["session"], entry["stamp"], entry["model"], entry["sidechain"], entry["tokens"],
                            entry["cwd"])
            if isinstance(identity, str):
                self.recent.append(identity)
        self.pending = {}
        self.state["recent"] = self.recent[-RECENT_IDS:]
        self.state["session"] = self.state.get("session") or self.session_hint


class CodexReader:
    """Reads Codex rollouts. `token_count` events carry the running total; the difference to the previous total is
    what that turn used, so a day boundary inside a long session splits correctly and a repeated event adds nothing."""

    def __init__(self, state, session_hint):
        self.state = state
        self.state.setdefault("session", session_hint)
        self.state.setdefault("previous", None)
        self.accumulator = None

    def feed(self, record):
        payload = record.get("payload")
        if not isinstance(payload, dict):
            return
        kind = record.get("type")
        if kind == "session_meta":
            if isinstance(payload.get("id"), str):
                self.state["session"] = payload["id"]
            if isinstance(payload.get("cwd"), str):
                self.state["cwd"] = payload["cwd"]
            self.state["sidechain"] = "agent_path" in payload
        elif kind == "turn_context":
            if isinstance(payload.get("model"), str):
                self.state["model"] = payload["model"]
            if isinstance(payload.get("cwd"), str):
                self.state["cwd"] = payload["cwd"]
        elif kind == "event_msg" and payload.get("type") == "token_count":
            self.count(record, payload)

    def count(self, record, payload):
        info = payload.get("info")
        stamp = parse_time(record.get("timestamp"))
        if not isinstance(info, dict) or stamp is None or not isinstance(info.get("total_token_usage"), dict):
            return
        total = info["total_token_usage"]
        names = ("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens")
        current = {name: whole(total.get(name)) for name in names}
        previous = self.state["previous"]
        self.state["previous"] = current
        delta = current if previous is None else {name: current[name] - previous[name] for name in names}
        if any(value < 0 for value in delta.values()):
            # The running total went back (a new conversation in the file): the turn's own usage is the amount.
            last = info.get("last_token_usage")
            delta = {name: whole(last.get(name)) for name in names} if isinstance(last, dict) else current
        if not any(delta.values()):
            return
        cached = min(delta["cached_input_tokens"], delta["input_tokens"])
        tokens = {"input": delta["input_tokens"] - cached, "output": delta["output_tokens"], "cache_read": cached,
                  "cache_write_5m": 0, "cache_write_1h": 0, "reasoning": delta["reasoning_output_tokens"]}
        self.accumulator.add(self.state["session"], stamp, self.state.get("model") or "unknown",
                             self.state.get("sidechain", False), tokens, self.state.get("cwd"))

    def finish(self, accumulator):
        pass


def read_lines(path, offset, limit_bytes):
    """Complete lines from `offset`: ([line bytes], new offset). An oversized line is skipped, a trailing partial
    line is left for the next read."""
    lines = []
    with path.open("rb") as stream:
        stream.seek(offset)
        position = offset
        while position - offset < limit_bytes:
            line = stream.readline(MAX_LINE + 1)
            if not line:
                break
            if not line.endswith(b"\n"):
                if len(line) > MAX_LINE:
                    # Skip the rest of an oversized record.
                    while True:
                        rest = stream.readline(MAX_LINE)
                        if not rest or rest.endswith(b"\n"):
                            break
                    position = stream.tell()
                    continue
                break
            position += len(line)
            if len(line) <= MAX_LINE:
                lines.append(line)
    return lines, position


class AgentStats:
    def __init__(self, path):
        self.path = str(path)
        self.refreshing = threading.Lock()
        if self.path != ":memory:":
            os.close(os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600))
            os.chmod(self.path, 0o600)
        self.memory = sqlite3.connect(":memory:", check_same_thread=False) if self.path == ":memory:" else None
        with closing(self.connect()) as db, db:
            db.execute("""
                CREATE TABLE IF NOT EXISTS stat_files (
                    path TEXT PRIMARY KEY, agent TEXT NOT NULL, account TEXT NOT NULL, inode INTEGER NOT NULL,
                    size INTEGER NOT NULL, offset INTEGER NOT NULL, session TEXT, state TEXT NOT NULL DEFAULT '{}'
                )""")
            db.execute("""
                CREATE TABLE IF NOT EXISTS stat_rows (
                    path TEXT NOT NULL, agent TEXT NOT NULL, account TEXT NOT NULL, session TEXT NOT NULL,
                    day TEXT NOT NULL, model TEXT NOT NULL, sidechain INTEGER NOT NULL,
                    input INTEGER NOT NULL, output INTEGER NOT NULL, cache_read INTEGER NOT NULL,
                    cache_write_5m INTEGER NOT NULL, cache_write_1h INTEGER NOT NULL, reasoning INTEGER NOT NULL,
                    requests INTEGER NOT NULL, first_at REAL NOT NULL, last_at REAL NOT NULL, cwd TEXT,
                    PRIMARY KEY (path, session, day, model, sidechain)
                )""")
            db.execute("CREATE INDEX IF NOT EXISTS stat_rows_day ON stat_rows(day)")
            db.execute("""
                CREATE TABLE IF NOT EXISTS stat_names (
                    agent TEXT NOT NULL, session TEXT NOT NULL, name TEXT NOT NULL, tmux TEXT, seen_at INTEGER NOT NULL,
                    PRIMARY KEY (agent, session)
                )""")

    def connect(self):
        if self.memory is not None:
            return _Shared(self.memory)
        return sqlite3.connect(self.path, timeout=5)

    # Scanning

    def discover(self, home):
        """[(path, agent, account folder name)] of every transcript file on this host."""
        found = []
        for agent, subfolder in (("claude", "projects"), ("codex", "sessions")):
            for folder in agent_launch.account_folders(agent_launch.AGENTS[agent], home):
                try:
                    root = folder.resolve() / subfolder
                    walker = list(os.walk(root))
                except OSError:
                    continue
                for directory, _, names in walker:
                    found.extend((Path(directory) / name, agent, folder.name) for name in names
                                 if name.endswith(".jsonl") and (agent == "claude" or name.startswith("rollout-")))
        return found

    def refresh(self, home, budget=DEFAULT_BUDGET):
        """Read new transcript lines for up to `budget` seconds. True when everything is read; False when more is
        left (call again), or when another refresh is already running."""
        if not self.refreshing.acquire(blocking=False):
            return False
        try:
            deadline = time.monotonic() + budget
            with closing(self.connect()) as db:
                known = {row[0]: row[1:] for row in db.execute("SELECT path, inode, size, offset FROM stat_files")}
                present = set()
                complete = True
                for path, agent, account in self.discover(home):
                    present.add(str(path))
                    try:
                        status = path.stat()
                    except OSError:
                        continue
                    before = known.get(str(path))
                    if before and before[0] == status.st_ino and before[2] == status.st_size == before[1]:
                        continue
                    if time.monotonic() >= deadline:
                        complete = False
                        continue
                    if not self.read_file(db, path, agent, account, status, before, deadline):
                        complete = False
                # Files that are gone keep their numbers: a deleted transcript is still spend that happened.
                return complete
        finally:
            self.refreshing.release()

    def read_file(self, db, path, agent, account, status, before, deadline):
        row = db.execute("SELECT state, session FROM stat_files WHERE path = ?", (str(path),)).fetchone()
        offset, state = 0, {}
        if before and before[0] == status.st_ino and status.st_size >= before[2]:
            offset, state = before[2], json.loads(row[0]) if row else {}
        elif before:
            # The file shrank or was replaced: its numbers are read again from the start.
            with db:
                db.execute("DELETE FROM stat_rows WHERE path = ?", (str(path),))
        hint = path.stem[-36:] if agent == "codex" else (
            path.parent.parent.name if path.parent.name == "subagents" else path.stem)
        reader = (ClaudeReader if agent == "claude" else CodexReader)(state, hint)
        accumulator = Accumulator()
        if agent == "codex":
            reader.accumulator = accumulator
        position = offset
        finished = True
        try:
            while True:
                lines, position_after = read_lines(path, position, 16 * 1024 * 1024)
                for line in lines:
                    # Most records are conversation text: only the few that carry numbers are parsed.
                    if not any(marker in line for marker in MARKERS[agent]):
                        continue
                    try:
                        record = json.loads(line)
                    except (ValueError, RecursionError):
                        continue
                    if isinstance(record, dict):
                        reader.feed(record)
                position = position_after
                if not lines or position >= status.st_size:
                    break
                if time.monotonic() >= deadline:
                    finished = False
                    break
        except OSError:
            return False
        reader.finish(accumulator)
        with db:
            for (session, day, model, sidechain), data in accumulator.rows.items():
                db.execute("""
                    INSERT INTO stat_rows(path, agent, account, session, day, model, sidechain, input, output, cache_read,
                        cache_write_5m, cache_write_1h, reasoning, requests, first_at, last_at, cwd)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(path, session, day, model, sidechain) DO UPDATE SET
                        input = input + excluded.input, output = output + excluded.output,
                        cache_read = cache_read + excluded.cache_read,
                        cache_write_5m = cache_write_5m + excluded.cache_write_5m,
                        cache_write_1h = cache_write_1h + excluded.cache_write_1h,
                        reasoning = reasoning + excluded.reasoning, requests = requests + excluded.requests,
                        first_at = MIN(first_at, excluded.first_at), last_at = MAX(last_at, excluded.last_at),
                        cwd = COALESCE(excluded.cwd, cwd)
                """, (str(path), agent, account, session, day, model, sidechain, *(data[c] for c in COLUMNS),
                      data["requests"], data["first"], data["last"], data["cwd"]))
            # The size stored is what was read, so a file that grew while it was read is read again.
            stored = status.st_size if finished and position >= status.st_size else position
            db.execute("""
                INSERT INTO stat_files(path, agent, account, inode, size, offset, session, state)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET inode = excluded.inode, size = excluded.size, offset = excluded.offset,
                    session = excluded.session, state = excluded.state
            """, (str(path), agent, account, status.st_ino, stored if finished else 0, position,
                  state.get("session") or hint, json.dumps(state)))
        return finished

    # Names of live sessions

    def remember_live(self, live, now=None):
        """`live` is {transcript path: (tmux session name, display name)}. The name is stored with the session, so it
        is still shown once the session is gone."""
        now = int(now if now is not None else time.time())
        with closing(self.connect()) as db, db:
            for path, (tmux, name) in live.items():
                row = db.execute("SELECT agent, session FROM stat_files WHERE path = ?", (str(path),)).fetchone()
                if row and row[1]:
                    db.execute("""
                        INSERT INTO stat_names(agent, session, name, tmux, seen_at) VALUES (?, ?, ?, ?, ?)
                        ON CONFLICT(agent, session) DO UPDATE SET name = excluded.name, tmux = excluded.tmux,
                            seen_at = excluded.seen_at
                    """, (row[0], row[1], name, tmux, now))

    # Query

    def report(self, home, days=DEFAULT_DAYS, live=(), now=None):
        """Per day and per session numbers for the last `days` days (today included), in local time."""
        now = now if now is not None else time.time()
        days = max(1, min(int(days), MAX_DAYS))
        first_day = (datetime.fromtimestamp(now) - timedelta(days=days - 1)).strftime("%Y-%m-%d")
        live = {str(path) for path in live}
        titles, plans = {}, {}
        for agent in ("claude", "codex"):
            for folder in agent_launch.account_folders(agent_launch.AGENTS[agent], home):
                titles[(agent, folder.name)] = agent_usage.account_title(agent, folder.name)
                if agent == "claude":
                    plans[(agent, folder.name)] = agent_usage.claude_plan(folder, home)
        with closing(self.connect()) as db:
            rows = db.execute(f"""
                SELECT path, agent, account, session, day, model, sidechain, {", ".join(COLUMNS)}, requests,
                       first_at, last_at, cwd FROM stat_rows WHERE day >= ?
            """, (first_day,)).fetchall()
            names = {(agent, session): (name, tmux) for agent, session, name, tmux in
                     db.execute("SELECT agent, session, name, tmux FROM stat_names")}
        day_sums, sessions = {}, {}
        for (path, agent, account, session, day, model, sidechain, *rest) in rows:
            tokens = dict(zip(COLUMNS, rest[:len(COLUMNS)]))
            requests, first_at, last_at, cwd = rest[len(COLUMNS):]
            cost = cost_of(model, tokens)
            total = sum(tokens[c] for c in COLUMNS if c != "reasoning")
            entry = day_sums.setdefault((day, agent, account, model), {
                **{c: 0 for c in COLUMNS}, "requests": 0, "cost": None})
            self.fold(entry, tokens, requests, cost)
            record = sessions.setdefault((agent, account, session), {
                **{c: 0 for c in COLUMNS}, "requests": 0, "cost": None, "models": {}, "first_at": first_at,
                "last_at": last_at, "project_path": None, "project_at": 0, "live": False, "subagent_tokens": 0,
                "subagent_requests": 0, "subagent_cost": None, "unpriced_tokens": 0})
            self.fold(record, tokens, requests, cost)
            record["models"][model] = record["models"].get(model, 0) + total
            record["first_at"] = min(record["first_at"], first_at)
            record["last_at"] = max(record["last_at"], last_at)
            if cost is None:
                record["unpriced_tokens"] += total
            if sidechain:
                record["subagent_tokens"] += total
                record["subagent_requests"] += requests
                if cost is not None:
                    record["subagent_cost"] = (record["subagent_cost"] or 0) + cost
            # A project is named by the session's own folder; a subagent in a worktree only when nothing else is known.
            weight = last_at - (1e12 if sidechain else 0)
            if cwd and (record["project_path"] is None or weight > record["project_at"]):
                record["project_path"], record["project_at"] = cwd, weight
            if path in live:
                record["live"] = True
        day_list = []
        for (day, agent, account, model), entry in sorted(day_sums.items()):
            day_list.append({"date": day, "agent": agent, "account": account,
                             "account_title": titles.get((agent, account), account),
                             "plan": plans.get((agent, account)), "model": model, **entry,
                             "total_tokens": sum(entry[c] for c in COLUMNS if c != "reasoning"),
                             "cache_write": entry["cache_write_5m"] + entry["cache_write_1h"]})
        session_list = []
        for (agent, account, session), record in sessions.items():
            name, tmux = names.get((agent, session), (None, None))
            path = record["project_path"]
            session_list.append({
                "id": session, "agent": agent, "account": account, "account_title": titles.get((agent, account), account),
                "plan": plans.get((agent, account)),
                "models": [model for model, _ in sorted(record["models"].items(), key=lambda item: -item[1])],
                "project": Path(path).name if path else None, "project_path": path,
                "first_at": int(record["first_at"]), "last_at": int(record["last_at"]),
                **{c: record[c] for c in COLUMNS}, "cache_write": record["cache_write_5m"] + record["cache_write_1h"],
                "total_tokens": sum(record[c] for c in COLUMNS if c != "reasoning"),
                "requests": record["requests"], "cost": record["cost"], "unpriced_tokens": record["unpriced_tokens"],
                "live": record["live"], "name": name, "tmux_session": tmux if record["live"] else None,
                "subagent_tokens": record["subagent_tokens"], "subagent_requests": record["subagent_requests"],
                "subagent_cost": record["subagent_cost"]})
        session_list.sort(key=lambda item: -item["last_at"])
        return {"days": day_list, "sessions": session_list, "prices_version": PRICES_VERSION,
                "range_days": days, "first_day": first_day}

    @staticmethod
    def fold(target, tokens, requests, cost):
        for column in COLUMNS:
            target[column] += tokens[column]
        target["requests"] += requests
        if cost is not None:
            target["cost"] = (target["cost"] or 0) + cost


class _Shared:
    """A connection wrapper for the in-memory database: `closing` must not close the shared connection."""

    def __init__(self, connection):
        self.connection = connection

    def __getattr__(self, name):
        return getattr(self.connection, name)

    def __enter__(self):
        return self.connection.__enter__()

    def __exit__(self, *exc):
        return self.connection.__exit__(*exc)

    def close(self):
        pass
