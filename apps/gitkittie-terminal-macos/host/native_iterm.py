"""Opt-in access to the logged-in user's ordinary iTerm2 panes."""

import asyncio
import hashlib
import json
from collections.abc import AsyncIterator
from dataclasses import dataclass, field

import iterm2
from aiohttp import web
from iterm2.capabilities import supports_screenshot
from iterm2.notifications import SubscriptionException
from iterm2.rpc import async_variable
from websockets.exceptions import WebSocketException


class NativeITerm:
    def __init__(self):
        self.connection = None
        self.connecting = None
        self.retry_after = 0
        self.captures = {}
        self.metadata_requests = asyncio.Semaphore(8)

    async def app(self):
        loop = asyncio.get_running_loop()
        if self.connection is None or not self.connection.websocket.open:
            if self.connecting is None or self.connecting.done():
                if loop.time() < self.retry_after:
                    raise web.HTTPServiceUnavailable(text="iTerm2 is unavailable. Check its Python API permission.")
                self.connecting = asyncio.create_task(self.connect())
            try:
                self.connection = await asyncio.wait_for(asyncio.shield(self.connecting), 3)
            except (OSError, TimeoutError, WebSocketException, iterm2.RPCException) as error:
                self.retry_after = loop.time() + 15
                raise web.HTTPServiceUnavailable(text="iTerm2 is unavailable. Check its Python API permission.") from error
        try:
            return await asyncio.wait_for(iterm2.async_get_app(self.connection), 3)
        except (TimeoutError, WebSocketException, iterm2.RPCException) as error:
            raise web.HTTPServiceUnavailable(text="iTerm2 did not return its session list.") from error

    async def connect(self):
        # Request desktop authorization away from the host event loop. A pending
        # macOS prompt must not stall tmux or block other inventory requests.
        await asyncio.to_thread(iterm2.Connection().authenticate, True)
        return await iterm2.Connection.async_create()

    async def panes(self):
        app = await self.app()
        if not supports_screenshot(app.connection):
            raise web.HTTPServiceUnavailable(text="This iTerm2 version does not support live screen captures.")
        return [session for window in app.windows for tab in window.tabs
                if not tab.tmux_connection_id for session in tab.sessions]

    async def resolve(self, identity: str, generation: str):
        for pane in await self.panes():
            if pane.session_id == identity == generation:
                if await self.title(pane) is not None:
                    return pane
                break
        raise web.HTTPConflict(text="This iTerm2 pane changed. Refresh the session list.")

    async def restart_plan(self, identity, generation):
        pane = await self.resolve(identity, generation)
        app = await self.app()
        window, tab = app.get_window_and_tab_for_session(pane)
        if window is None or tab is None or tab.tmux_connection_id:
            raise web.HTTPConflict(text="The iTerm2 pane is no longer in its original tab.")
        try:
            profile, variables = await asyncio.wait_for(asyncio.gather(
                pane.async_get_profile(),
                async_variable(pane.connection, identity, gets=["path", "jobName", "jobPid", "pid", "shell"]),
            ), timeout=3)
            directory, program, job_pid, pid, shell = map(json.loads, variables.variable_response.values)
        except (TimeoutError, TypeError, ValueError, WebSocketException, iterm2.RPCException) as error:
            raise web.HTTPConflict(text="iTerm2 could not verify the pane's current launch details.") from error
        custom = profile.use_custom_command == iterm2.Profile.USE_CUSTOM_COMMAND_ENABLED
        profile_name = profile.name or "Default"
        plan = {
            "id": identity, "window": window.window_id, "tab": tab.tab_id,
            "siblings": sorted(item.session_id for item in tab.sessions if item.session_id != identity),
            "profile": profile_name, "custom": custom, "directory": directory or "",
            "program": program or "iTerm2 process", "pid": int(job_pid or pid or 0),
            "launch": "Configured command" if custom else shell or "Login shell",
        }
        digest = hashlib.sha256(json.dumps([plan, profile.guid, profile.command], sort_keys=True).encode())
        plan["fingerprint"] = digest.hexdigest()
        return pane, plan

    async def restart(self, pane):
        try:
            await asyncio.wait_for(pane.async_restart(only_if_exited=False), 3)
        except (TimeoutError, WebSocketException, iterm2.RPCException) as error:
            raise web.HTTPServiceUnavailable(text="iTerm2 did not confirm the restart request.") from error

    async def replacement(self, plan):
        app = await self.app()
        tab = app.get_tab_by_id(plan["tab"])
        window = app.get_window_for_tab(plan["tab"])
        if tab is None or window is None or window.window_id != plan["window"]:
            return None
        in_tab = {pane.session_id: pane for pane in tab.sessions}
        siblings = set(plan["siblings"])
        extra = in_tab.keys() - siblings
        if siblings <= in_tab.keys() and len(extra) == 1 and plan["id"] not in extra:
            pane = in_tab[extra.pop()]
            title = await self.title(pane)
            if title is not None:
                return pane.session_id, title
        return None

    async def history(self, identity, generation, limit):
        pane = await self.resolve(identity, generation)
        try:
            async with asyncio.timeout(4):
                async with iterm2.Transaction(pane.connection):
                    info = await pane.async_get_line_info()
                    end = info.overflow + info.scrollback_buffer_height + info.mutable_area_height
                    start = max(info.overflow, end - limit)
                    lines = await pane.async_get_contents(start, end - start)
            return [line.string for line in lines]
        except (TimeoutError, WebSocketException, iterm2.RPCException) as error:
            raise web.HTTPServiceUnavailable(text="iTerm2 could not read this pane's history.") from error

    async def rename(self, pane, name):
        try:
            await asyncio.wait_for(pane.async_set_variable("user.gitKittieDisplayName", name), 3)
        except (TimeoutError, WebSocketException, iterm2.RPCException) as error:
            raise web.HTTPServiceUnavailable(text="iTerm2 did not confirm the name change.") from error

    async def close_pane(self, identity, generation):
        pane = await self.resolve(identity, generation)
        try:
            await asyncio.wait_for(pane.async_close(force=True), 3)
        except (TimeoutError, WebSocketException, iterm2.RPCException) as error:
            raise web.HTTPServiceUnavailable(text="iTerm2 did not confirm that the pane closed.") from error

    async def title(self, pane):
        title, _ = await self.metadata(pane)
        return title

    async def metadata(self, pane):
        fallback = pane.name or "iTerm2 Pane"
        try:
            async with self.metadata_requests:
                result = await asyncio.wait_for(
                    async_variable(pane.connection, pane.session_id,
                                   gets=["autoName", "tmuxRole", "user.gitKittieAgentState", "user.gitKittieDisplayName"]), 2)
        except (TimeoutError, WebSocketException, iterm2.RPCException):
            return fallback, None
        response = result.variable_response
        if len(response.values) != 4:
            return fallback, None
        name, tmux_role, report, display_name = map(json.loads, response.values)
        if tmux_role in ("gateway", "client"):
            return None, None
        return display_name or name or fallback, report

    async def frames(self, pane) -> AsyncIterator[bytes]:
        identity = pane.session_id
        capture = self.captures.get(identity)
        if capture is None:
            capture = Capture()
            self.captures[identity] = capture
            capture.task = asyncio.create_task(self.capture(pane, capture))
        queue = asyncio.Queue(maxsize=1)
        capture.subscribers.add(queue)
        if capture.task.done():
            queue.put_nowait(None)
        elif capture.latest is not None:
            queue.put_nowait(capture.latest)
        try:
            while (image := await queue.get()) is not None:
                yield image
        finally:
            capture.subscribers.discard(queue)
            if not capture.subscribers:
                self.captures.pop(identity, None)
                capture.task.cancel()
                await asyncio.gather(capture.task, return_exceptions=True)

    async def capture(self, pane, capture):
        try:
            async with pane.get_screen_streamer(want_contents=False) as updates:
                while True:
                    image = await asyncio.wait_for(pane.async_screenshot(), 3)
                    if len(image) > 16 * 1024 * 1024:
                        return
                    if image != capture.latest:
                        capture.latest = image
                        capture.publish(image)
                    # Coalesce bursts and check for a closed pane while idle.
                    await asyncio.sleep(.25)
                    try:
                        await asyncio.wait_for(updates.async_get(), 2)
                    except TimeoutError:
                        continue
        except (TimeoutError, WebSocketException, iterm2.RPCException, SubscriptionException):
            pass
        finally:
            capture.publish(None)

    async def type(self, pane, text: str):
        try:
            await asyncio.wait_for(pane.async_send_text(text, suppress_broadcast=True), 2)
        except (WebSocketException, iterm2.RPCException) as error:
            raise ConnectionError("The iTerm2 pane did not accept input.") from error

    async def close(self):
        if self.connecting is not None and not self.connecting.done():
            self.connecting.cancel()
            await asyncio.gather(self.connecting, return_exceptions=True)
        if self.connection is not None:
            await self.connection.websocket.close()


@dataclass
class Capture:
    task: asyncio.Task | None = None
    latest: bytes | None = None
    subscribers: set[asyncio.Queue] = field(default_factory=set)

    def publish(self, frame):
        for queue in self.subscribers:
            if queue.full():
                queue.get_nowait()
            queue.put_nowait(frame)
