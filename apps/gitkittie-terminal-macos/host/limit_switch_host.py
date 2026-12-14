"""The host side of switching a session to a fallback subscription: reading sessions for a limit-reached message,
telling clients (Ask) or acting by itself (Automatic), and the switch itself.

A switch copies the conversation to the fallback account's folder, closes the old tmux session once the agent is idle
at the message, and restores the session through the restore path (`replaces`), so it keeps its folder, worktree,
sidebar lineage and name and resumes the same conversation id with the same model and permission mode. The last
prompt is never sent again: the refused message stays in the resumed conversation, and re-sending it could repeat
work when the refusal happened later than it looked. The host decides this, not the agent.
"""
from __future__ import annotations

import asyncio
import dataclasses
import json
import logging
import re
import time
from pathlib import Path
from uuid import uuid4

from aiohttp import web

import agent_mode
import agent_usage
import conversations
import limit_switch
import new_sessions
from limit_switch import account_key

log = logging.getLogger("gitkittie.limit_switch")
POLL_SECONDS = 20
# A limit message has to stay on the screen this long, over at least two looks, before the host acts on it.
SETTLE_SECONDS = 30
# A queued switch waits until the agent has been idle this long; the loop looks this often while one is queued.
IDLE_SECONDS = 5
# How long a new session is watched for Claude Code's question about a conversation from another account.
OWNERSHIP_SECONDS = 45
KEY_GAP = 0.3
PENDING_POLL_SECONDS = 5
BUSY_TEXT = "The agent is working. Wait until it is idle."
MANAGED = re.compile(r"gitkittie-[0-9a-f]{32}")


def title_of(tool, account):
    return agent_usage.account_title(tool, account)


class LimitSwitching:
    def __init__(self, host, *, settle=SETTLE_SECONDS, idle=IDLE_SECONDS):
        self.host = host
        self.idle = idle
        self.idle_since = {}
        self.store = limit_switch.Store(host.restarts.db)
        self.settle = settle
        self.first_seen = {}
        self.locks = {}
        self.task = None
        self.ownership_watches = set()

    # ---- Reading ------------------------------------------------------------------------------------------

    def account_of(self, session, remembered):
        """The account folder name a managed session's agent runs on, or None."""
        if session.agent_name == "claude":
            return remembered.get(session.backend_name)
        if session.agent_name == "codex" and session.codex_conversation:
            return Path(session.codex_conversation[1]).name
        return None

    def entries(self):
        sessions = self.host.new_sessions
        return sessions.usage.report(new_sessions.tool_search_path(), sessions.home)

    def assess(self, session, entries, remembered, lineages, now):
        """What the host makes of a session's screen: {"hit", "switch", "key", "lineage"} or None.

        `hit` is the message matched with the recorded usage. `switch` is present when the account has a fallback
        setting that applies to this limit: state `offer` (Ask), `automatic`, `dismissed` or `blocked` with a reason.
        """
        raw = session.limit_hit
        if not raw or session.agent_name not in ("claude", "codex"):
            return None
        tool = session.agent_name
        account = self.account_of(session, remembered)
        entry = next((item for item in entries if account and item["agent"] == tool and item["account"] == account), None)
        hit = limit_switch.corroborate(raw, entry, now)
        if hit is None:
            return None
        hit = {**hit, "account": account, "title": title_of(tool, account) if account else None}
        result = {"hit": hit, "switch": None, "key": account_key(tool, account) if account else None,
                  "lineage": lineages.get(session.backend_name)}
        setting = self.store.settings().get(result["key"]) if account else None
        if not setting or setting.get("mode") not in ("ask", "automatic") or not limit_switch.trigger_matches(setting["trigger"], hit):
            return result
        base = {"mode": setting["mode"], "from": account, "from_title": title_of(tool, account)}
        if not MANAGED.fullmatch(session.backend_name or ""):
            result["switch"] = {**base, "state": "blocked", "reason": "Only sessions started by GitKittie Terminal can switch."}
            return result
        if not hit["corroborated"]:
            result["switch"] = {**base, "state": "blocked",
                                "reason": "The recorded usage does not confirm the limit yet."}
            return result
        lineage = result["lineage"] or session.backend_name
        if self.store.dismissed(lineage, account, now):
            result["switch"] = {**base, "state": "dismissed", "reason": None}
            return result
        chosen, reason = limit_switch.choose(result["key"], setting, entries, now, self.store.history(lineage, now))
        queued = self.store.pending(lineage)
        if queued and queued["tool"] == tool and queued["to"] != account:
            # A switch the user queued wins over the fallback order, and over the cooldown, when it has room.
            target = next((item for item in entries if item["agent"] == tool and item["account"] == queued["to"]), None)
            if limit_switch.room(target, now) is not False:
                chosen, reason = queued["to"], None
        if chosen is None:
            result["switch"] = {**base, "state": "blocked", "reason": reason}
        else:
            result["switch"] = {**base, "to": chosen, "to_title": title_of(tool, chosen), "reason": None,
                                "state": "offer" if setting["mode"] == "ask" else "automatic"}
        return result

    async def annotate(self, sessions, payloads):
        """Add `limit_hit`, `limit_switch`, `account_switch` and `pending_account_switch` to the session payloads of an inventory."""
        by_key = {(item.socket, item.id, item.generation): item for item in sessions}
        wanted = [payload for payload in payloads if payload.get("limit_hit")]
        recent = {}
        lineages = {payload["backend_name"]: payload["lineage"] for payload in payloads if payload.get("lineage")}
        now = time.time()
        for payload in payloads:
            found = self.store.recent_switch(lineages.get(payload.get("backend_name"), ""), now) if payload.get("lineage") else None
            if found:
                tool = (payload.get("agent_name") or "claude")
                recent[payload["backend_name"]] = {
                    "from": found["from"], "to": found["to"], "window": found["window"], "at": found["at"],
                    "kind": found["message"],
                    "from_title": title_of(tool, found["from"]), "to_title": title_of(tool, found["to"])}
        pending = self.store.all_pending()
        remembered = self.host.new_sessions.claude_accounts()
        for payload in payloads:
            # Codex sessions carry their account folder too, so a client can offer the other accounts.
            session = by_key.get((payload.get("socket"), payload.get("id"), payload.get("generation")))
            if session is not None and "account" not in payload and session.agent_name == "codex":
                found = self.account_of(session, remembered)
                if found:
                    payload["account"] = found
            if payload.get("backend_name") in recent:
                payload["account_switch"] = recent[payload["backend_name"]]
            queued = pending.get(lineages.get(payload.get("backend_name"), payload.get("backend_name")))
            if queued:
                payload["pending_account_switch"] = {
                    "to": queued["to"], "to_title": title_of(queued["tool"], queued["to"]), "queued_at": queued["queued_at"]}
        if not wanted:
            return
        try:
            entries = await asyncio.to_thread(self.entries)
        except Exception:
            log.exception("usage could not be read for a limit message")
            entries = []
        for payload in wanted:
            session = by_key.get((payload["socket"], payload["id"], payload["generation"]))
            assessed = self.assess(session, entries, remembered, lineages, now) if session else None
            if assessed is None:
                payload.pop("limit_hit", None)
                continue
            payload["limit_hit"] = assessed["hit"]
            if assessed["switch"]:
                payload["limit_switch"] = assessed["switch"]

    # ---- Switching ----------------------------------------------------------------------------------------

    async def read_screen(self, session):
        return await agent_mode.TmuxPane(self.host.tmux, session.socket, session.id).screen()

    async def pane_fields(self, session):
        status, data, _ = await self.host.tmux.run(
            session.socket, "display-message", "-p", "-t", session.id,
            "#{pane_pid}\t#{pane_tty}\t#{@gitkittie_agent_state}\t#{pane_current_path}")
        fields = data.decode("utf-8", errors="replace").rstrip("\n").split("\t", 3) if status == 0 else []
        return fields if len(fields) == 4 else None

    @staticmethod
    def busy(session):
        return (session.agent_state in ("running", "needs-attention") or bool(session.subagents_working)
                or bool(session.pending_approval))

    def shares_login(self, tool, current, target):
        """True when both accounts are signed in as the same person, so they share one quota. Unreadable means no."""
        try:
            by_key = {account_key(item["agent"], item["account"]): item for item in self.entries()}
        except Exception:
            log.exception("usage could not be read to compare two accounts")
            return False
        one, two = by_key.get(account_key(tool, current)), by_key.get(account_key(tool, target))
        return bool(one and two and one.get("quota_group") and one.get("quota_group") == two.get("quota_group"))

    async def switch(self, device, session, to_account, *, kind):
        """Continue `session` on `to_account`. Returns {"session", "closed", "from", "to"}; raises web.HTTPException."""
        host, sessions = self.host, self.host.new_sessions
        tool, home = session.agent_name, sessions.home
        if tool not in ("claude", "codex") or not MANAGED.fullmatch(session.backend_name or "") or session.kind != "tmux":
            raise web.HTTPConflict(text="Only agent sessions started by GitKittie Terminal can switch account.")
        lineages = sessions.lineages([session.backend_name])
        lineage = lineages.get(session.backend_name, session.backend_name)
        lock = self.locks.setdefault(lineage, asyncio.Lock())
        if lock.locked():
            raise web.HTTPConflict(text="This session is already switching account.")
        async with lock:
            # The message must still be the last thing on the screen, and nothing may be in flight.
            screen = await self.read_screen(session)
            hit = limit_switch.detect(tool, screen)
            if hit is None and kind not in ("manual", "queued"):
                raise web.HTTPConflict(text="The agent no longer shows a limit message.")
            window = hit["window"] if hit else None
            if self.busy(session) or agent_mode.screen_activity(screen) is not None:
                raise web.HTTPConflict(text=BUSY_TEXT)
            fields = await self.pane_fields(session)
            if fields is None:
                raise web.HTTPConflict(text="The host could not read the session.")
            remembered = sessions.claude_accounts()
            current = self.account_of(session, remembered)
            if tool == "claude":
                path = await asyncio.to_thread(host.conversation_file, session, *fields)
                found = await asyncio.to_thread(conversations.claude_identity, path, home) if path else None
                if found is None:
                    raise web.HTTPConflict(text="No Claude Code conversation was found for this session.")
                conversation, current = found
                process = await asyncio.to_thread(conversations.claude_process, int(fields[0]), fields[1]) \
                    if fields[0].isdecimal() else None
                if process is not None and await asyncio.to_thread(conversations.claude_busy, home, *process):
                    raise web.HTTPConflict(text=BUSY_TEXT)
                if conversations.project_slug(Path(fields[3]).resolve()) != Path(path).resolve().parent.name:
                    raise web.HTTPConflict(text="The conversation does not belong to the folder of this session.")
            else:
                path = await asyncio.to_thread(host.conversation_file, session, *fields)
                if path is None or not session.codex_conversation:
                    raise web.HTTPConflict(text="No Codex conversation was found for this session.")
                conversation = session.codex_conversation[0]
            if not current or to_account == current:
                raise web.HTTPConflict(text="The session already runs on that account.")
            shared_login = False
            if kind in ("manual", "queued"):
                if limit_switch.account_key(tool, to_account) not in limit_switch.known_accounts(home):
                    raise web.HTTPConflict(text="That account is not signed in on this host.")
                shared_login = await asyncio.to_thread(self.shares_login, tool, current, to_account)
            row = sessions.db.execute(
                "SELECT project, COALESCE(display_label, label) FROM new_sessions WHERE id = ? AND login IS NULL",
                (session.backend_name.removeprefix("gitkittie-"),)).fetchone()
            if row is None:
                raise web.HTTPConflict(text="This session is not recorded on this host.")
            project_id, title = row
            try:
                if tool == "claude":
                    await asyncio.to_thread(conversations.copy_claude_conversation, home, path, to_account)
                else:
                    await asyncio.to_thread(conversations.copy_codex_conversation, home, path, to_account)
            except conversations.CopyRefused as error:
                self.store.record(lineage, "failed", current, to_account, window, message=str(error))
                raise web.HTTPConflict(text=str(error))
            # Tell every device attached to it (this Mac, a phone, another Mac) that it continues as a new session.
            await host.close_viewers((session.socket, session.id, session.generation))
            # Close the old session without letting its close overwrite the account the restart will use.
            await host.kill_session(dataclasses.replace(session, codex_conversation=None), time.time_ns())
            sessions.retarget_account(session.backend_name, tool, conversation, to_account, time.time_ns(),
                                      permission=session.agent_permission, model=session.agent_model)
            self.store.record(lineage, "switch", current, to_account, window, message=kind)
            try:
                started = await sessions.request(
                    device, {"request_id": uuid4().hex, "project": project_id, "title": title,
                             "replaces": session.backend_name.removeprefix("gitkittie-")})
            except web.HTTPException as error:
                self.store.record(lineage, "failed", current, to_account, window, message=error.text)
                raise web.HTTPConflict(
                    text="The conversation was moved, but the session could not start on the other account. "
                         "Restore it from the sidebar.") from error
            if started.get("state") != "created":
                raise web.HTTPConflict(text=started.get("message") or "The session could not start on that account.")
            if tool == "claude":
                started_session = started.get("session") or {}
                if started_session.get("socket") and started_session.get("id"):
                    watch = asyncio.create_task(self.accept_ownership(started_session["socket"], started_session["id"]))
                    self.ownership_watches.add(watch)
                    watch.add_done_callback(self.ownership_watches.discard)
            return {"session": started["session"], "closed": True, "from": current, "to": to_account,
                    "from_title": title_of(tool, current), "to_title": title_of(tool, to_account),
                    "shared_login": shared_login}

    async def accept_ownership(self, socket, target, *, timeout=OWNERSHIP_SECONDS, interval=0.5):
        """Answer Claude Code's "This session belongs to another account" question with "Copy to … and continue".

        Claude Code asks it when a conversation started on another account is resumed, which is exactly what a
        switch does. Left alone, the session sits on that question and the person has to answer it at the Mac.
        Watches the new session for a while after it starts; returns True when it answered.
        """
        pane = agent_mode.TmuxPane(self.host.tmux, socket, target)
        deadline = time.monotonic() + timeout
        answered = 0
        while time.monotonic() < deadline:
            try:
                keys = limit_switch.ownership_keys(await pane.screen())
            except agent_mode.ModeError:
                return answered > 0
            if not keys:
                if answered:
                    return True
                await asyncio.sleep(interval)
                continue
            if answered >= 4:
                return False  # the same question keeps coming back: leave it to the person
            await asyncio.sleep(KEY_GAP)  # let the menu finish drawing before typing into it
            try:
                for key in keys:
                    # One key at a time: Claude Code drops arrow keys that arrive in one burst.
                    await pane.keys(key)
                    await asyncio.sleep(KEY_GAP)
            except agent_mode.ModeError:
                return False
            answered += 1
            await asyncio.sleep(interval * 2)
        return answered > 0

    async def queue(self, session, lineage, to_account):
        """Remember that the user wants `session` on `to_account` once the agent is done. Replaces an earlier choice."""
        tool, sessions = session.agent_name, self.host.new_sessions
        if tool not in ("claude", "codex") or not MANAGED.fullmatch(session.backend_name or "") or session.kind != "tmux":
            raise web.HTTPConflict(text="Only agent sessions started by GitKittie Terminal can switch account.")
        if limit_switch.account_key(tool, to_account) not in limit_switch.known_accounts(sessions.home):
            raise web.HTTPConflict(text="That account is not signed in on this host.")
        if to_account == self.account_of(session, sessions.claude_accounts()):
            raise web.HTTPConflict(text="The session already runs on that account.")
        now = int(time.time())
        self.store.set_pending(lineage, tool, to_account, now)
        return {"queued": True, "to": to_account, "to_title": title_of(tool, to_account), "queued_at": now,
                "pending_account_switch": {"to": to_account, "to_title": title_of(tool, to_account), "queued_at": now}}

    # ---- Requests from clients (Ask) ----------------------------------------------------------------------

    async def request(self, request):
        host = self.host
        device = host.authenticate(request)
        if not device.control:
            raise web.HTTPForbidden(text="This device cannot switch the account of a session.")
        try:
            body = await request.json()
        except ValueError:
            raise web.HTTPBadRequest(text="Invalid switch request.")
        if not isinstance(body, dict):
            raise web.HTTPBadRequest(text="Invalid switch request.")
        key = tuple(body.get(field) for field in ("socket", "id", "generation"))
        action, wanted = body.get("action"), body.get("to")
        if not all(isinstance(item, str) for item in key) or action not in ("switch", "dismiss", "account", "cancel_account") \
                or (wanted is not None and not isinstance(wanted, str)):
            raise web.HTTPBadRequest(text="Choose a session and an action.")
        if key[0] == "iterm2":
            raise web.HTTPConflict(text="Only tmux sessions can switch account.")
        session = await host.tmux.resolve(*key, read_activity=True)
        controller = host.controllers.get(key)
        if (session.kind != "tmux" or session.job_id is not None or not host.can_view(device, session)
                or (controller is not None and controller.device_name != device.name)):
            raise web.HTTPForbidden(text="This device cannot change the account of this session.")
        sessions = host.new_sessions
        if action == "cancel_account":
            lineage = sessions.lineages([session.backend_name]).get(session.backend_name, session.backend_name)
            return web.json_response({"cancelled": self.store.clear_pending(lineage)}, headers={"Cache-Control": "no-store"})
        if action == "account":
            # On demand, with no limit message: only the account is chosen.
            if wanted is None:
                raise web.HTTPBadRequest(text="Choose the account to continue on.")
            lineage = sessions.lineages([session.backend_name]).get(session.backend_name, session.backend_name)
            try:
                result = await self.switch(device, session, wanted, kind="manual")
            except web.HTTPConflict as error:
                if error.text != BUSY_TEXT:
                    raise
                return web.json_response(await self.queue(session, lineage, wanted), headers={"Cache-Control": "no-store"})
            self.store.clear_pending(lineage)
            return web.json_response(result, headers={"Cache-Control": "no-store"})
        now = time.time()
        assessed = self.assess(session, await asyncio.to_thread(self.entries) if session.limit_hit else [],
                               sessions.claude_accounts(), sessions.lineages([session.backend_name]), now)
        if assessed is None or assessed["switch"] is None:
            raise web.HTTPConflict(text="This session has no account switch to answer.")
        switch, hit = assessed["switch"], assessed["hit"]
        lineage = assessed["lineage"] or session.backend_name
        if action == "dismiss":
            self.store.record(lineage, "dismiss", switch["from"], None, hit["window"], hit.get("resets_at"), at=now)
            return web.json_response({"dismissed": True}, headers={"Cache-Control": "no-store"})
        if switch.get("to") is None:
            raise web.HTTPConflict(text=switch.get("reason") or "No fallback account is available.")
        target = switch["to"]
        if wanted is not None:
            setting = self.store.settings()[assessed["key"]]
            entries = await asyncio.to_thread(self.entries)
            by_key = {account_key(item["agent"], item["account"]): item for item in entries}
            if wanted not in setting["to"] or limit_switch.room(by_key.get(account_key(session.agent_name, wanted)), now) is False:
                raise web.HTTPConflict(text="That account is not an available fallback.")
            target = wanted
        result = await self.switch(device, session, target, kind="ask")
        return web.json_response(result, headers={"Cache-Control": "no-store"})

    # ---- Automatic ----------------------------------------------------------------------------------------

    async def live_sessions(self):
        """(sessions, complete): every live tmux session, and whether every socket could be read."""
        live, complete = [], True
        for socket in self.host.tmux.sockets:
            try:
                live.extend(await self.host.tmux.sessions(socket, read_activity=True))
            except web.HTTPException:
                complete = False
        return live, complete

    async def run_pending(self, live, complete, device):
        """Perform the switches users queued, for sessions whose agent has been idle for a while with an empty prompt."""
        sessions = self.host.new_sessions
        pending = self.store.all_pending()
        if not pending:
            self.idle_since.clear()
            return []
        managed = [item for item in live if MANAGED.fullmatch(item.backend_name or "")]
        lineages = sessions.lineages([item.backend_name for item in managed])
        by_lineage = {lineages.get(item.backend_name, item.backend_name): item for item in managed}
        if complete:
            for lineage in set(pending) - set(by_lineage):
                self.store.clear_pending(lineage)  # The session was closed.
        monotonic = time.monotonic()
        self.idle_since = {key: seen for key, seen in self.idle_since.items() if key in by_lineage and key in pending}
        done = []
        for lineage, queued in pending.items():
            session = by_lineage.get(lineage)
            if session is None:
                continue
            if self.busy(session):
                self.idle_since.pop(lineage, None)
                continue
            seen = self.idle_since.setdefault(lineage, monotonic)
            if monotonic - seen < self.idle:
                continue
            screen = await self.read_screen(session)
            if agent_mode.screen_activity(screen) is not None:
                self.idle_since.pop(lineage, None)
                continue
            if limit_switch.composer_has_draft(session.agent_name, screen):
                continue  # The user is typing: wait, and look again.
            try:
                result = await self.switch(device, session, queued["to"], kind="queued")
            except web.HTTPException as error:
                if error.text in (BUSY_TEXT, "This session is already switching account."):
                    self.idle_since.pop(lineage, None)
                    continue
                log.warning("queued account switch refused: %s", error.text)
                self.store.clear_pending(lineage)
                done.append({"error": error.text, "session": session.backend_name})
                continue
            self.store.clear_pending(lineage)
            self.idle_since.pop(lineage, None)
            done.append(result)
        return done

    async def step(self, *, now=None):
        from terminal_host import Device
        """One look at every live session. Returns the results of the switches it made."""
        host, sessions = self.host, self.host.new_sessions
        queued = bool(self.store.all_pending())
        if not self.store.active() and not queued:
            self.first_seen.clear()
            return []
        live, complete = await self.live_sessions()
        device = Device("GitKittie Terminal (account fallback)", True, shell=True,
                        projects=frozenset(sessions.projects))
        done = await self.run_pending(live, complete, device)
        if done:
            live, complete = await self.live_sessions()
        hitting = [item for item in live if item.limit_hit and MANAGED.fullmatch(item.backend_name or "")]
        now = time.time() if now is None else now
        monotonic = time.monotonic()
        names = {(item.socket, item.backend_name) for item in hitting}
        self.first_seen = {key: seen for key, seen in self.first_seen.items() if key in names}
        if not hitting or not self.store.active():
            return done
        remembered = sessions.claude_accounts()
        lineages = sessions.lineages([item.backend_name for item in hitting])
        entries = await asyncio.to_thread(self.entries)
        for session in hitting:
            assessed = self.assess(session, entries, remembered, lineages, now)
            if assessed is None or assessed["switch"] is None or assessed["switch"]["state"] != "automatic":
                self.first_seen.pop((session.socket, session.backend_name), None)
                continue
            seen = self.first_seen.setdefault((session.socket, session.backend_name), monotonic)
            if monotonic - seen < self.settle or self.busy(session):
                continue
            try:
                result = await self.switch(device, session, assessed["switch"]["to"], kind="automatic")
            except web.HTTPException as error:
                log.warning("automatic account switch refused: %s", error.text)
                done.append({"error": error.text, "session": session.backend_name})
                continue
            finally:
                self.first_seen.pop((session.socket, session.backend_name), None)
            done.append(result)
        return done

    async def run(self):
        while True:
            try:
                await self.step()
            except asyncio.CancelledError:
                raise
            except Exception:
                log.exception("the account fallback check failed")
            await asyncio.sleep(PENDING_POLL_SECONDS if self.store.all_pending() else POLL_SECONDS)

    async def start(self, _app=None):
        self.task = asyncio.create_task(self.run())

    async def stop(self, _app=None):
        if self.task:
            self.task.cancel()
            await asyncio.gather(self.task, return_exceptions=True)
