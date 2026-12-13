"""Route tools to explicitly identified MuseScore documents through a local broker."""

from __future__ import annotations

import asyncio
import json
import os
import subprocess
import sys
import uuid
from copy import copy
from pathlib import Path

import websockets
from fastmcp.exceptions import ToolError

from .websocket_client import MuseScoreClient

ROOT = Path(__file__).resolve().parents[2]


class MultiMuseScoreClient(MuseScoreClient):
    """Selection belongs to this MCP session, never to the foreground window."""

    def __init__(
        self, port: int = 8766, *, autostart: bool = True, timeout: float = 35
    ) -> None:
        """Configure the local broker and start with an empty selection."""
        self.port = port
        self.uri = f"ws://127.0.0.1:{port}/client"
        self.autostart = autostart
        self.timeout = timeout
        self.selected_instance = None
        self.selected_score = None
        self._start_lock = asyncio.Lock()

    async def _health(self) -> bool:
        writer = None
        try:
            try:
                reader, writer = await asyncio.wait_for(
                    asyncio.open_connection("127.0.0.1", self.port), 1
                )
            except (OSError, asyncio.TimeoutError):
                return False
            writer.write(
                b"GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
            )
            await writer.drain()
            # TCP reads may end anywhere in the headers or body. Read the whole
            # bounded HTTP response before validating the broker's identity.
            try:
                headers = await asyncio.wait_for(
                    reader.readuntil(b"\r\n\r\n"), 2
                )
                lines = headers.decode("ascii").split("\r\n")
                if len(headers) > 8192 or lines[0].split()[1] != "200":
                    raise ValueError("Unexpected HTTP response")
                fields = dict(line.split(":", 1) for line in lines[1:] if line)
                lengths = [
                    value.strip()
                    for key, value in fields.items()
                    if key.lower() == "content-length"
                ]
                if len(lengths) != 1 or not 0 < int(lengths[0]) <= 8192:
                    raise ValueError("Invalid health response length")
                body = await asyncio.wait_for(
                    reader.readexactly(int(lengths[0])), 2
                )
                data = json.loads(body)
            except (
                OSError,
                asyncio.TimeoutError,
                ValueError,
                IndexError,
                asyncio.IncompleteReadError,
                asyncio.LimitOverrunError,
            ) as exc:
                raise RuntimeError(
                    f"Port {self.port} is occupied by an incompatible or unresponsive service"
                ) from exc
            if (
                not isinstance(data, dict)
                or data.get("service") != "musescore-mcp-broker"
                or data.get("version") != 1
            ):
                raise RuntimeError(
                    f"Port {self.port} is occupied by an incompatible service"
                )
            return True
        finally:
            if writer:
                writer.close()
                try:
                    await writer.wait_closed()
                except OSError:
                    pass

    async def ensure_broker(self) -> None:
        """Ensure the broker is reachable, starting it if configured."""
        async with self._start_lock:
            if await self._health():
                return
            if not self.autostart:
                raise ConnectionError("MuseScore broker is not running")
            runtime = ROOT / ".runtime"
            runtime.mkdir(exist_ok=True)
            flags = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0
            with (runtime / "broker.log").open("ab") as log:
                subprocess.Popen(
                    [
                        sys.executable,
                        "-X",
                        "utf8",
                        str(ROOT / "src/bridge/broker.py"),
                        "--port",
                        str(self.port),
                    ],
                    cwd=ROOT,
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=log,
                    creationflags=flags,
                    start_new_session=(os.name != "nt"),
                )
            for _ in range(40):
                await asyncio.sleep(0.15)
                if await self._health():
                    return
            raise ConnectionError(
                f"MuseScore broker did not start; inspect {runtime / 'broker.log'}"
            )

    async def _request(self, action: str, **fields: object) -> dict:
        await self.ensure_broker()
        request_id = uuid.uuid4().hex
        # A new connection per request makes concurrent calls independent. Once a
        # command is sent it is never replayed: a missing reply may follow an edit.
        async with websockets.connect(
            self.uri, open_timeout=3, max_size=16 * 1024 * 1024
        ) as ws:
            await ws.send(
                json.dumps({"id": request_id, "action": action, **fields})
            )
            response = json.loads(
                await asyncio.wait_for(ws.recv(), self.timeout)
            )
            if response.get("id") != request_id:
                raise RuntimeError("Broker response ID mismatch")
            if "error" in response:
                return {"error": response["error"]}
            return response["result"]

    async def list_instances(self) -> dict:
        """Include this session’s selection in the broker listing."""
        try:
            result = await self._request("list_instances")
            return {**result, "selected_instance_id": self.selected_instance}
        except Exception as exc:
            return {"error": str(exc)}

    async def select_instance(self, instance_id: str) -> dict:
        """Bind subsequent edits to a connected instance and its document."""
        listing = await self.list_instances()
        if "error" in listing:
            return listing
        instance = next(
            (
                i
                for i in listing["instances"]
                if i["instance_id"] == instance_id
            ),
            None,
        )
        if instance is None:
            return {
                "error": "Instance is unavailable. Call list_musescore_instances again."
            }
        self.selected_instance = instance_id
        self.selected_score = instance.get("scoreId")
        return {"success": True, "selected": instance}

    async def for_instance(self, instance_id: str) -> MultiMuseScoreClient:
        """Pin a read or export to one document without changing the editing target."""
        scoped = copy(self)
        result = await scoped.select_instance(instance_id)
        if "error" in result:
            raise ToolError(result["error"])
        return scoped

    async def connect(self) -> bool:
        """Return whether the broker is available."""
        try:
            await self.ensure_broker()
            return True
        except Exception:
            return False

    async def send_command(
        self,
        action: str,
        params: dict | None = None,
        *,
        instance_id: str | None = None,
    ) -> dict:
        """Send one command after checking the target and document identity."""
        if instance_id is not None and (
            not isinstance(instance_id, str) or not instance_id
        ):
            return {
                "error": "instance_id must be a nonempty string; no command was sent."
            }
        listing = await self.list_instances()
        if "error" in listing:
            return listing
        instances = listing["instances"]
        target_id = (
            instance_id if instance_id is not None else self.selected_instance
        )
        if target_id is None:
            if len(instances) != 1:
                return {
                    "error": "Select a score using list_musescore_instances and select_musescore_instance.",
                    "instances": instances,
                }
            selected = await self.select_instance(instances[0]["instance_id"])
            if "error" in selected:
                return selected
            target_id = self.selected_instance
        target = next(
            (i for i in instances if i["instance_id"] == target_id), None
        )
        if target is None:
            return {
                "error": "The selected MuseScore instance disconnected. Select a target again; no command was sent."
            }
        expected = (
            target.get("scoreId")
            if instance_id is not None
            else self.selected_score
        )
        if expected != target.get("scoreId"):
            return {
                "error": "The selected instance changed documents. Select the intended score again; no command was sent."
            }
        if expected is None and action != "ping":
            return {
                "error": "The selected MuseScore instance has no identified open score. Open a score and select it again; no command was sent."
            }
        command = {"action": action, "params": params or {}}
        if expected is not None:
            command["expectedScoreId"] = expected
        try:
            return await self._request(
                "command", instanceId=target_id, command=command
            )
        except Exception as exc:
            return {
                "error": f"Connection failed: {exc}. Outcome may be unknown; command was not retried."
            }

    async def close(self) -> None:
        """There are no persistent sockets to close; the shared broker remains available."""
