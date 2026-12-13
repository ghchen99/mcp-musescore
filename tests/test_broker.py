"""Broker integration checks against real loopback WebSocket connections."""

import asyncio
import json
from contextlib import asynccontextmanager

import pytest
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed, InvalidStatus
from websockets.typing import Origin

from src.bridge.broker import serve


def run(coro):
    return asyncio.run(coro)


async def send(socket, message):
    await socket.send(json.dumps(message))


async def receive(socket):
    return json.loads(await asyncio.wait_for(socket.recv(), 2))


def endpoint(broker, path):
    return f"ws://127.0.0.1:{broker.port}/{path}"


@asynccontextmanager
async def plugin(broker, instance_id, name=None):
    async with connect(endpoint(broker, "plugin")) as socket:
        await send(
            socket,
            {
                "type": "register",
                "instanceId": instance_id,
                "score": {
                    "name": name or instance_id,
                    "scoreId": instance_id + "-score",
                    "numMeasures": 4,
                },
            },
        )
        assert await receive(socket) == {
            "type": "registered",
            "instanceId": instance_id,
        }
        yield socket


async def request(client, request_id, instance_id, action="getScore"):
    await send(
        client,
        {
            "id": request_id,
            "action": "command",
            "instanceId": instance_id,
            "command": {
                "action": action,
                "params": {},
                "expectedScoreId": instance_id + "-score",
            },
        },
    )


async def reply(socket, command, value):
    await send(
        socket,
        {
            "type": "response",
            "id": command["id"],
            "result": {"status": "success", "result": value},
        },
    )


async def assert_no_message(socket):
    with pytest.raises(asyncio.TimeoutError):
        await asyncio.wait_for(socket.recv(), 0.05)


def test_health_empty_list_and_browser_origin_rejected():
    async def check():
        async with serve(port=0) as broker:
            reader, writer = await asyncio.open_connection(
                "127.0.0.1", broker.port
            )
            writer.write(
                b"GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
            )
            await writer.drain()
            response = await asyncio.wait_for(reader.read(), 2)
            writer.close()
            await writer.wait_closed()
            headers, body = response.split(b"\r\n\r\n", 1)
            assert b"200 OK" in headers
            assert b"Content-Type: application/json" in headers
            assert json.loads(body) == {
                "service": "musescore-mcp-broker",
                "version": 1,
            }
            async with connect(endpoint(broker, "client")) as client:
                await send(client, {"id": "list", "action": "list_instances"})
                assert await receive(client) == {
                    "id": "list",
                    "result": {"instances": [], "count": 0},
                }
            for route in ("client", "plugin"):
                for origin in ("https://example.com", "null"):
                    with pytest.raises(InvalidStatus) as exc:
                        async with connect(
                            endpoint(broker, route), origin=Origin(origin)
                        ):
                            pass
                    assert exc.value.response.status_code == 403

    run(check())


def test_two_instances_identity_heartbeat_and_explicit_routing():
    async def check():
        async with serve(port=0) as broker:
            async with (
                plugin(broker, "a", "未命名乐谱") as a,
                plugin(broker, "b", "present") as b,
            ):
                async with connect(endpoint(broker, "client")) as client:
                    await send(
                        client, {"id": "list", "action": "list_instances"}
                    )
                    result = (await receive(client))["result"]
                    assert result["count"] == 2
                    scores = {
                        score["instance_id"]: score
                        for score in result["instances"]
                    }
                    assert scores["a"]["name"] == "未命名乐谱"
                    assert scores["b"]["scoreId"] == "b-score"
                    await request(client, "read-b", "b")
                    command = await receive(b)
                    assert command["type"] == "command"
                    assert command["command"] == {
                        "action": "getScore",
                        "params": {},
                        "expectedScoreId": "b-score",
                    }
                    await assert_no_message(a)
                    await reply(b, command, {"title": "present"})
                    assert await receive(client) == {
                        "id": "read-b",
                        "result": {
                            "status": "success",
                            "result": {"title": "present"},
                        },
                    }
                    await send(
                        a,
                        {
                            "type": "heartbeat",
                            "score": {
                                "name": "new tab",
                                "scoreId": "new-score",
                            },
                        },
                    )
                    assert await receive(a) == {"type": "pong"}
                    await send(
                        client, {"id": "new-list", "action": "list_instances"}
                    )
                    updated = (await receive(client))["result"]["instances"]
                    assert (
                        next(x for x in updated if x["instance_id"] == "a")[
                            "scoreId"
                        ]
                        == "new-score"
                    )

    run(check())


def test_serial_per_plugin_parallel_across_plugins_and_response_ids():
    async def check():
        async with serve(port=0) as broker:
            async with plugin(broker, "a") as a, plugin(broker, "b") as b:
                async with connect(endpoint(broker, "client")) as client:
                    await request(client, "a1", "a", "appendMeasure")
                    a1 = await receive(a)
                    await request(client, "a2", "a", "appendMeasure")
                    await request(client, "b1", "b")
                    b1 = await receive(b)
                    await assert_no_message(a)
                    await send(
                        a,
                        {
                            "type": "response",
                            "id": b1["id"],
                            "result": "wrong-socket",
                        },
                    )
                    await assert_no_message(client)
                    await reply(b, b1, "b-result")
                    assert (await receive(client))["id"] == "b1"
                    await reply(a, a1, "a-first")
                    assert (await receive(client))["id"] == "a1"
                    a2 = await receive(a)
                    assert a2["id"] != a1["id"]
                    await reply(a, a1, "late-duplicate")
                    await assert_no_message(client)
                    await reply(a, a2, "a-second")
                    result = await receive(client)
                    assert result["id"] == "a2"
                    assert result["result"]["result"] == "a-second"

    run(check())


def test_disconnected_write_fails_without_fallback_or_replay():
    async def check():
        async with serve(port=0) as broker:
            async with plugin(broker, "a") as a, plugin(broker, "b") as b:
                async with connect(endpoint(broker, "client")) as client:
                    await request(client, "write", "a", "appendMeasure")
                    await receive(a)
                    await a.close()
                    assert (await receive(client))["error"][
                        "code"
                    ] == "instance_disconnected"
                    await assert_no_message(b)
                    async with plugin(broker, "a") as replacement:
                        await assert_no_message(replacement)
                        await request(client, "unknown", "missing")
                        assert (await receive(client))["error"][
                            "code"
                        ] == "instance_not_found"
                        await assert_no_message(replacement)
                        await assert_no_message(b)

    run(check())


def test_replaced_socket_cleanup_preserves_new_instance_and_drops_queued_writes():
    async def check():
        async with serve(port=0) as broker:
            async with plugin(broker, "a") as old:
                async with connect(endpoint(broker, "client")) as client:
                    await request(client, "old-write", "a", "appendMeasure")
                    await receive(old)
                    await request(client, "queued-write", "a", "appendMeasure")
                    # A separate list response proves queued-write was consumed.
                    await send(
                        client, {"id": "barrier", "action": "list_instances"}
                    )
                    assert (await receive(client))["id"] == "barrier"
                    async with plugin(broker, "a", "replacement") as new:
                        failures = [
                            await receive(client),
                            await receive(client),
                        ]
                        assert {x["id"] for x in failures} == {
                            "old-write",
                            "queued-write",
                        }
                        assert all(
                            x["error"]["code"] == "instance_disconnected"
                            for x in failures
                        )
                        await assert_no_message(new)
                        await send(
                            client, {"id": "list", "action": "list_instances"}
                        )
                        result = (await receive(client))["result"]
                        assert result["count"] == 1
                        assert result["instances"][0]["name"] == "replacement"
                        await request(client, "new-read", "a")
                        command = await receive(new)
                        await reply(new, command, "new")
                        assert (await receive(client))["id"] == "new-read"

    run(check())


def test_command_timeout_retires_connection_without_retry():
    async def check():
        async with serve(port=0, command_timeout=0.08) as broker:
            async with plugin(broker, "a") as a:
                async with connect(endpoint(broker, "client")) as client:
                    await request(client, "timeout", "a", "appendMeasure")
                    await receive(a)
                    response = await receive(client)
                    assert response["id"] == "timeout"
                    assert response["error"]["code"] == "command_timeout"
                    with pytest.raises(ConnectionClosed):
                        await a.recv()
                    async with plugin(broker, "a") as replacement:
                        await assert_no_message(replacement)

    run(check())


def test_disconnected_client_does_not_cancel_write_or_allow_overlap():
    async def check():
        async with serve(port=0) as broker:
            async with plugin(broker, "a") as a:
                async with (
                    connect(endpoint(broker, "client")) as first,
                    connect(endpoint(broker, "client")) as second,
                ):
                    await request(first, "first", "a", "appendMeasure")
                    first_command = await receive(a)
                    await first.close()
                    await request(second, "second", "a", "appendMeasure")
                    await assert_no_message(a)
                    await reply(a, first_command, "first done")
                    second_command = await receive(a)
                    await reply(a, second_command, "second done")
                    assert (await receive(second))["id"] == "second"

    run(check())


def test_disconnected_client_drops_queued_unsent_write():
    async def check():
        async with serve(port=0) as broker:
            async with plugin(broker, "a") as a:
                async with (
                    connect(endpoint(broker, "client")) as active,
                    connect(endpoint(broker, "client")) as abandoned,
                ):
                    await request(active, "first", "a", "appendMeasure")
                    first_command = await receive(a)
                    await request(abandoned, "queued", "a", "appendMeasure")
                    await send(
                        abandoned, {"id": "barrier", "action": "list_instances"}
                    )
                    assert (await receive(abandoned))["id"] == "barrier"
                    await abandoned.close()
                    await reply(a, first_command, "first done")
                    assert (await receive(active))["id"] == "first"
                    await assert_no_message(a)
                    await request(active, "next", "a", "getScore")
                    next_command = await receive(a)
                    assert next_command["command"]["action"] == "getScore"
                    await reply(a, next_command, "still connected")
                    assert (await receive(active))["id"] == "next"

    run(check())


def test_invalid_messages_and_registration_timeout():
    async def check():
        async with serve(port=0, registration_timeout=0.08) as broker:
            async with connect(endpoint(broker, "client")) as client:
                for value in (
                    "{",
                    "[]",
                    '{"id": []}',
                    '{"id":"x","action":"command"}',
                    '{"id":"y","action":"unknown"}',
                ):
                    await client.send(value)
                    assert (await receive(client))["error"][
                        "code"
                    ] == "invalid_request"
                await send(
                    client, {"id": "still-alive", "action": "list_instances"}
                )
                assert (await receive(client))["result"]["count"] == 0
            async with connect(endpoint(broker, "plugin")) as unregistered:
                with pytest.raises(ConnectionClosed):
                    await unregistered.recv()
            async with connect(endpoint(broker, "plugin")) as invalid:
                await send(invalid, {"type": "register", "instanceId": "bad"})
                assert (await receive(invalid))["error"][
                    "code"
                ] == "invalid_request"
                with pytest.raises(ConnectionClosed):
                    await invalid.recv()
            async with plugin(broker, "a") as a:
                await a.send("broken-json")
                assert (await receive(a))["error"]["code"] == "invalid_request"
                await send(
                    a, {"type": "heartbeat", "score": {"name": "still-alive"}}
                )
                assert await receive(a) == {"type": "pong"}

    run(check())


def test_malformed_plugin_response_is_not_success():
    async def check():
        async with serve(port=0) as broker:
            async with plugin(broker, "a") as a:
                async with connect(endpoint(broker, "client")) as client:
                    await request(client, "bad-response", "a")
                    command = await receive(a)
                    await send(a, {"type": "response", "id": command["id"]})
                    assert (await receive(client))["error"][
                        "code"
                    ] == "plugin_error"

    run(check())


def test_non_loopback_binding_is_rejected():
    async def check():
        for host in ("0.0.0.0", "192.168.1.1", "localhost"):
            with pytest.raises(ValueError, match="loopback"):
                async with serve(host=host, port=0):
                    pass

    run(check())
