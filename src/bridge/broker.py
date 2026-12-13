"""Route local MCP requests to explicitly identified MuseScore plugins.

Run with ``python -m src.bridge.broker``. Plugins connect to /plugin and MCP
clients connect to /client. Commands are never retried or redirected.
"""

from __future__ import annotations

import argparse
import asyncio
import ipaddress
import json
import logging
import uuid
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from datetime import datetime, timezone
from http import HTTPStatus
from typing import AsyncGenerator

from websockets.asyncio.server import ServerConnection
from websockets.asyncio.server import serve as websocket_serve
from websockets.exceptions import ConnectionClosed
from websockets.http11 import Request, Response
from websockets.protocol import State

LOG = logging.getLogger(__name__)
MAX_MESSAGE_SIZE = 16 * 1024 * 1024
SCORE_FIELDS = ("name", "title", "path", "numMeasures", "nstaves", "scoreId")


class BrokerError(Exception):
    """A routing or protocol error that can be returned to a client."""

    def __init__(self, code: str, message: str) -> None:
        """Associate a stable error code with a readable message."""
        super().__init__(message)
        self.code = code

    def as_dict(self) -> dict:
        """Encode the error for a broker response."""
        return {"code": self.code, "message": str(self)}


@dataclass(eq=False)
class Instance:
    """A connected plugin and its current document and pending commands."""

    instance_id: str
    socket: object
    score: dict
    connected_at: str = field(
        default_factory=lambda: datetime.now(timezone.utc).isoformat()
    )
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    pending: dict = field(default_factory=dict)
    disconnected: bool = False

    def describe(self) -> dict:
        """Return the public metadata for instance discovery."""
        return {
            **self.score,
            "instance_id": self.instance_id,
            "connected_at": self.connected_at,
        }

    def fail_pending(self, message: str) -> None:
        """Mark the connection closed and fail outstanding commands."""
        self.disconnected = True
        for future in self.pending.values():
            if not future.done():
                future.set_exception(
                    BrokerError("instance_disconnected", message)
                )


def decode_message(raw: str | bytes) -> dict:
    """Parse a JSON object from a text or binary frame."""
    try:
        message = json.loads(raw)
    except (ValueError, UnicodeDecodeError, TypeError) as exc:
        raise BrokerError("invalid_request", "Expected a JSON object.") from exc
    if not isinstance(message, dict):
        raise BrokerError("invalid_request", "Expected a JSON object.")
    return message


def score_info(value: object) -> dict:
    """Keep only public score metadata from a plugin update."""
    if value is None:
        return {
            "scoreId": None,
            "name": "",
            "title": "",
            "path": None,
            "numMeasures": 0,
            "nstaves": 0,
        }
    if not isinstance(value, dict):
        raise BrokerError("invalid_request", "score must be an object.")
    return {key: value[key] for key in SCORE_FIELDS if key in value}


async def send_json(socket: ServerConnection, message: dict) -> None:
    """Write one JSON message while preserving Unicode score titles."""
    await socket.send(json.dumps(message, ensure_ascii=False))


class Broker:
    """Route commands between MCP sessions and registered plugins."""

    def __init__(
        self, command_timeout: float = 30.0, registration_timeout: float = 5.0
    ) -> None:
        """Set command and registration timeouts in seconds."""
        if command_timeout <= 0 or registration_timeout <= 0:
            raise ValueError("Timeouts must be positive.")
        self.command_timeout = command_timeout
        self.registration_timeout = registration_timeout
        self.instances = {}
        self.port = 0

    def process_request(
        self, connection: ServerConnection, request: Request
    ) -> Response | None:
        """Serve health checks and validate WebSocket upgrade requests."""
        if request.path == "/health":
            response = connection.respond(
                HTTPStatus.OK,
                json.dumps(
                    {
                        "service": "musescore-mcp-broker",
                        "version": 1,
                    }
                ),
            )
            response.headers["Content-Type"] = "application/json"
            response.headers["Cache-Control"] = "no-store"
            return response
        if request.path not in ("/plugin", "/client"):
            return connection.respond(
                HTTPStatus.NOT_FOUND, "Unknown broker endpoint.\n"
            )
        # Reject all browser origins, including file:// and null origins. QML's
        # native WebSocket client and Python's client send no Origin header.
        if "Origin" in request.headers:
            return connection.respond(
                HTTPStatus.FORBIDDEN,
                "Browser WebSocket origins are not allowed.\n",
            )
        return None

    async def handle(self, socket: ServerConnection) -> None:
        """Dispatch a new connection to the handler for its endpoint."""
        try:
            if socket.request is None:
                return
            if socket.request.path == "/plugin":
                await self.handle_plugin(socket)
            else:
                await self.handle_client(socket)
        except ConnectionClosed:
            pass

    async def handle_plugin(self, socket: ServerConnection) -> None:
        """Track one plugin registration, score updates and command replies."""
        instance = None
        try:
            try:
                raw = await asyncio.wait_for(
                    socket.recv(), self.registration_timeout
                )
                registration = decode_message(raw)
                instance_id = registration.get("instanceId")
                if (
                    registration.get("type") != "register"
                    or not isinstance(instance_id, str)
                    or not instance_id
                    or len(instance_id) > 256
                ):
                    raise BrokerError(
                        "invalid_request",
                        "First message must register a nonempty instanceId (up to 256 characters).",
                    )
                if "score" not in registration:
                    raise BrokerError(
                        "invalid_request",
                        "Registration requires score metadata (or null when no score is open).",
                    )
                info = score_info(registration["score"])
            except asyncio.TimeoutError:
                await socket.close(
                    code=1008, reason="Plugin registration timed out."
                )
                return
            except BrokerError as exc:
                await send_json(
                    socket, {"type": "error", "error": exc.as_dict()}
                )
                await socket.close(
                    code=1008, reason="Invalid plugin registration."
                )
                return

            instance = Instance(instance_id, socket, info)
            previous = self.instances.get(instance_id)
            self.instances[instance_id] = instance
            if previous is not None:
                previous.fail_pending(
                    "Plugin connection was replaced; command outcome may be unknown."
                )
                await previous.socket.close(
                    code=1012, reason="Instance reconnected."
                )
            await send_json(
                socket, {"type": "registered", "instanceId": instance_id}
            )

            async for raw in socket:
                try:
                    message = decode_message(raw)
                    if message.get("type") == "heartbeat":
                        if "score" not in message:
                            raise BrokerError(
                                "invalid_request",
                                "Heartbeat requires score metadata.",
                            )
                        instance.score = score_info(message["score"])
                        await send_json(socket, {"type": "pong"})
                    elif message.get("type") == "response":
                        request_id = message.get("id")
                        if not isinstance(request_id, str):
                            raise BrokerError(
                                "invalid_request",
                                "Response id must be a string.",
                            )
                        future = instance.pending.get(request_id)
                        if future is not None and not future.done():
                            if "result" not in message:
                                future.set_exception(
                                    BrokerError(
                                        "plugin_error",
                                        "Plugin response is missing result.",
                                    )
                                )
                            else:
                                future.set_result(message["result"])
                        # Late or unknown responses must never satisfy another request.
                    else:
                        raise BrokerError(
                            "invalid_request", "Unknown plugin message type."
                        )
                except BrokerError as exc:
                    await send_json(
                        socket, {"type": "error", "error": exc.as_dict()}
                    )
        finally:
            if instance is not None:
                instance.fail_pending(
                    "Plugin disconnected; command outcome may be unknown. No retry was attempted."
                )
                if self.instances.get(instance.instance_id) is instance:
                    del self.instances[instance.instance_id]

    async def command(
        self,
        instance_id: str,
        command: dict,
        caller: ServerConnection | None = None,
    ) -> dict:
        """Serialize commands per instance and wait for the matching reply."""
        instance = self.instances.get(instance_id)
        if instance is None:
            raise BrokerError(
                "instance_not_found",
                f"MuseScore instance {instance_id!r} is not connected.",
            )
        async with instance.lock:
            # Waiting for another command isn't submission to MuseScore. A
            # caller that timed out or disconnected while queued must not cause
            # a delayed edit after it has stopped waiting. Once send begins, keep
            # the lock until the original response or timeout; never replay it.
            if caller is not None and caller.state is not State.OPEN:
                raise BrokerError(
                    "client_disconnected",
                    "Caller disconnected before this command was sent to MuseScore.",
                )
            if (
                instance.disconnected
                or self.instances.get(instance_id) is not instance
            ):
                raise BrokerError(
                    "instance_disconnected",
                    "The selected plugin disconnected. No command was sent to a replacement.",
                )
            request_id = uuid.uuid4().hex
            future = asyncio.get_running_loop().create_future()
            instance.pending[request_id] = future
            try:
                await send_json(
                    instance.socket,
                    {"type": "command", "id": request_id, "command": command},
                )
                return await asyncio.wait_for(future, self.command_timeout)
            except asyncio.TimeoutError as exc:
                # The plugin may already have applied a write. Retire this socket
                # so queued commands cannot overlap work whose outcome is unknown.
                instance.fail_pending(
                    "Plugin command timed out; connection retired without retry."
                )
                await instance.socket.close(
                    code=1011, reason="Command timed out; no retry."
                )
                raise BrokerError(
                    "command_timeout",
                    "MuseScore command timed out; outcome may be unknown. No retry was attempted.",
                ) from exc
            except ConnectionClosed as exc:
                raise BrokerError(
                    "instance_disconnected",
                    "Plugin disconnected; command outcome may be unknown. No retry was attempted.",
                ) from exc
            finally:
                instance.pending.pop(request_id, None)
                if not future.done():
                    future.cancel()
                elif not future.cancelled():
                    # If send failed at the same time as disconnect cleanup,
                    # consume the future's exception even though it wasn't awaited.
                    future.exception()

    async def respond(self, socket: ServerConnection, request: dict) -> None:
        """Send the result or error for one identified client request."""
        request_id = request.get("id")
        try:
            if (
                not isinstance(request_id, str)
                or not request_id
                or len(request_id) > 256
            ):
                raise BrokerError(
                    "invalid_request",
                    "Request id must be a nonempty string (up to 256 characters).",
                )
            if request.get("action") == "list_instances":
                instances = [
                    instance.describe()
                    for instance in self.instances.values()
                    if not instance.disconnected
                ]
                result = {"instances": instances, "count": len(instances)}
            elif request.get("action") == "command":
                instance_id = request.get("instanceId")
                command = request.get("command")
                if not isinstance(instance_id, str) or not instance_id:
                    raise BrokerError(
                        "invalid_request",
                        "command requires an explicit instanceId.",
                    )
                if (
                    not isinstance(command, dict)
                    or not isinstance(command.get("action"), str)
                    or not command["action"]
                ):
                    raise BrokerError(
                        "invalid_request",
                        "command must contain a nonempty action string.",
                    )
                if "params" in command and not isinstance(
                    command["params"], dict
                ):
                    raise BrokerError(
                        "invalid_request", "command.params must be an object."
                    )
                result = await self.command(instance_id, command, caller=socket)
            else:
                raise BrokerError("invalid_request", "Unknown client action.")
            response = {"id": request_id, "result": result}
        except BrokerError as exc:
            response = {"id": request_id, "error": exc.as_dict()}
        await send_json(socket, response)

    async def handle_client(self, socket: ServerConnection) -> None:
        """Serve requests until the MCP client disconnects."""
        tasks = set()
        active_ids = set()

        async def run_request(request: dict) -> None:
            try:
                await self.respond(socket, request)
            except ConnectionClosed:
                pass
            finally:
                active_ids.discard(request.get("id"))

        try:
            async for raw in socket:
                request_id = None
                try:
                    request = decode_message(raw)
                    request_id = request.get("id")
                    if not isinstance(request_id, str) or not request_id:
                        raise BrokerError(
                            "invalid_request",
                            "Request id must be a nonempty string.",
                        )
                    if request_id in active_ids:
                        raise BrokerError(
                            "invalid_request",
                            "Request id is already in flight.",
                        )
                    if len(tasks) >= 64:
                        raise BrokerError(
                            "invalid_request",
                            "Too many in-flight requests (maximum 64).",
                        )
                except BrokerError as exc:
                    await send_json(
                        socket, {"id": request_id, "error": exc.as_dict()}
                    )
                    continue
                active_ids.add(request_id)
                task = asyncio.create_task(run_request(request))
                tasks.add(task)
                task.add_done_callback(tasks.discard)
        finally:
            # An already submitted write keeps its lock until response/timeout.
            # Commands still waiting for that lock check this socket's state
            # before sending, so an abandoned queued write never executes later.
            if tasks:
                await asyncio.gather(*tasks, return_exceptions=True)


@asynccontextmanager
async def serve(
    host: str = "127.0.0.1",
    port: int = 8766,
    command_timeout: float = 30.0,
    registration_timeout: float = 5.0,
) -> AsyncGenerator[Broker, None]:
    """Run a loopback-only broker; ``broker.port`` supports ephemeral test ports."""
    try:
        loopback = ipaddress.ip_address(host).is_loopback
    except ValueError:
        loopback = False
    if not loopback:
        raise ValueError(
            "The MuseScore broker may only bind a loopback IP address."
        )
    broker = Broker(command_timeout, registration_timeout)
    async with websocket_serve(
        broker.handle,
        host,
        port,
        origins=[None],
        process_request=broker.process_request,
        max_size=MAX_MESSAGE_SIZE,
        compression=None,
        close_timeout=2,
    ) as server:
        broker.port = server.sockets[0].getsockname()[1]
        LOG.info("MuseScore broker listening on %s:%s", host, broker.port)
        yield broker


async def _run(args: argparse.Namespace) -> None:
    async with serve(
        port=args.port,
        command_timeout=args.command_timeout,
        registration_timeout=args.registration_timeout,
    ):
        await asyncio.Future()


def main() -> None:
    """Run the local MuseScore broker."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8766)
    parser.add_argument("--command-timeout", type=float, default=30)
    parser.add_argument("--registration-timeout", type=float, default=5)
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO)
    try:
        asyncio.run(_run(args))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
