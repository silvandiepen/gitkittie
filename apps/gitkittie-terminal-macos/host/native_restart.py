"""Durable restart requests for ordinary iTerm2 panes."""

import asyncio
import json
import re
from uuid import UUID

from aiohttp import web


class NativeRestarts:
    def __init__(self, adapter, database, input_lock):
        self.adapter = adapter
        self.db = database
        self.input_lock = input_lock
        self.pending = {}
        self.active = set()
        self.reserve = asyncio.Lock()
        with self.db:
            self.db.execute("""
                CREATE TABLE IF NOT EXISTS native_restarts (
                    id TEXT PRIMARY KEY, owner TEXT NOT NULL, plan TEXT NOT NULL, result TEXT
                )
            """)

    async def close(self):
        await asyncio.gather(*self.pending.values(), return_exceptions=True)

    async def preview(self, identity, generation):
        _, plan = await self.adapter.restart_plan(identity, generation)
        return {
            "shell": plan["launch"], "native_fingerprint": plan["fingerprint"],
            "profile": plan["profile"], "native_custom_command": plan["custom"],
            "panes": [{
                "id": identity, "pid": plan["pid"], "index": 0, "window": plan["profile"],
                "directory": plan["directory"], "program": plan["program"], "exited": False, "exited_at": "",
            }],
        }

    async def request(self, owner, data):
        try:
            key = str(UUID(data["request_id"]))
            identity = data["session"]
            fingerprint = data["native_fingerprint"]
            if (not isinstance(identity, str) or not identity or data["generation"] != identity
                    or data["pane"] != identity or not re.fullmatch(r"[0-9a-f]{64}", fingerprint)
                    or data.get("force_after") is not None):
                raise ValueError()
        except (KeyError, TypeError, ValueError, AttributeError):
            raise web.HTTPBadRequest(text="A confirmed iTerm2 restart plan is required.")

        async with self.reserve:
            row = self.db.execute("SELECT owner, plan, result FROM native_restarts WHERE id = ?", (key,)).fetchone()
            if row:
                plan = json.loads(row[1])
                if (row[0], plan["id"], plan["fingerprint"]) != (owner, identity, fingerprint):
                    raise web.HTTPConflict(text="This restart ID is already in use.")
                if key not in self.pending:
                    return json.loads(row[2]) if row[2] is not None else await self.reconcile(key, plan)
            else:
                if identity in self.active:
                    raise web.HTTPConflict(text="This pane already has a restart in progress.")
                _, plan = await self.adapter.restart_plan(identity, identity)
                if plan["fingerprint"] != fingerprint:
                    raise web.HTTPConflict(text="The iTerm2 pane or its launch settings changed. Review them again.")
                with self.db:
                    self.db.execute("INSERT INTO native_restarts(id, owner, plan) VALUES (?, ?, ?)",
                                    (key, owner, json.dumps(plan)))
                self.active.add(identity)
                self.pending[key] = asyncio.create_task(self.execute(key, plan))
            task = self.pending[key]
        return await asyncio.shield(task)

    async def status(self, owner, key):
        row = self.db.execute("SELECT plan, result FROM native_restarts WHERE id = ? AND owner = ?",
                              (key, owner)).fetchone()
        if not row:
            return None
        if row[1] is not None:
            return json.loads(row[1])
        if key in self.pending:
            return {"request_id": key, "state": "running", "message": "iTerm2 is restarting this pane."}
        return await self.reconcile(key, json.loads(row[0]))

    async def execute(self, key, plan):
        identity = plan["id"]
        try:
            async with self.input_lock:
                pane, actual = await self.adapter.restart_plan(identity, identity)
                if actual["fingerprint"] != plan["fingerprint"]:
                    return self.record(key, "failed", "The iTerm2 pane changed before restart.")
                try:
                    await self.adapter.restart(pane)
                except web.HTTPServiceUnavailable:
                    return await self.reconcile(key, plan)
            deadline = asyncio.get_running_loop().time() + 3
            while asyncio.get_running_loop().time() < deadline:
                if replacement := await self.adapter.replacement(plan):
                    return self.record(key, "restarted", "iTerm2 created a new process in the selected pane.", replacement)
                await asyncio.sleep(.12)
            return await self.reconcile(key, plan)
        except web.HTTPConflict as error:
            return self.record(key, "failed", error.text)
        except web.HTTPServiceUnavailable:
            return await self.reconcile(key, plan)
        finally:
            self.pending.pop(key, None)
            self.active.discard(identity)

    async def reconcile(self, key, plan):
        replacement = None
        try:
            replacement = await self.adapter.replacement(plan)
        except web.HTTPException:
            message = "The host could not verify what happened in iTerm2."
        else:
            message = ("The host found a replacement pane in the original tab."
                       if replacement else "The host could not confirm that iTerm2 restarted the pane.")
        return self.record(key, "interrupted", message, replacement)

    def record(self, key, state, message, replacement=None):
        result = {"request_id": key, "state": state, "message": message}
        if replacement:
            identity, title = replacement
            result["replacement"] = {
                "socket": "iterm2", "id": identity, "generation": identity,
                "name": title, "windows": 1, "clients": 0, "kind": "iterm2",
            }
        with self.db:
            self.db.execute("UPDATE native_restarts SET result = ? WHERE id = ?", (json.dumps(result), key))
        return result
