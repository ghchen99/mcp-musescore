"""Exercise the MCP routing client against the real loopback broker."""

import asyncio
import json
import runpy
import shutil
import socket
import sys
from pathlib import Path

import pytest
from fastmcp import Client
from test_broker import assert_no_message, plugin, receive, reply, run, send

from src.bridge.broker import serve
from src.client import multi_client
from src.client.multi_client import MultiMuseScoreClient


def test_no_ambiguous_selection_explicit_reads_and_selected_edits():
    async def check():
        async with serve(port=0) as broker:
            client = MultiMuseScoreClient(broker.port, autostart=False)
            async with (
                plugin(broker, "a", "untitled") as a,
                plugin(broker, "b", "present") as b,
            ):
                assert await client._health()
                assert await client.connect()
                assert "error" in await client.send_command(
                    "appendMeasure", {"count": 1}
                )
                await assert_no_message(a)
                await assert_no_message(b)
                read_a = asyncio.create_task(
                    client.send_command("getScore", instance_id="a")
                )
                read_b = asyncio.create_task(
                    client.send_command("getScore", instance_id="b")
                )
                command_a, command_b = await asyncio.gather(
                    receive(a), receive(b)
                )
                assert command_a["command"]["expectedScoreId"] == "a-score"
                assert command_b["command"]["expectedScoreId"] == "b-score"
                await reply(b, command_b, {"analysis": {"title": "present"}})
                await reply(a, command_a, {"analysis": {"title": "untitled"}})
                assert (await read_a)["result"]["analysis"][
                    "title"
                ] == "untitled"
                assert (await read_b)["result"]["analysis"][
                    "title"
                ] == "present"
                assert client.selected_instance is None
                assert (await client.select_instance("a"))["success"]
                edit = asyncio.create_task(
                    client.send_command("appendMeasure", {"count": 2})
                )
                command = await receive(a)
                assert command["command"] == {
                    "action": "appendMeasure",
                    "params": {"count": 2},
                    "expectedScoreId": "a-score",
                }
                await assert_no_message(b)
                await reply(a, command, {"success": True})
                assert await edit == {
                    "status": "success",
                    "result": {"success": True},
                }
                explicit_read = asyncio.create_task(
                    client.send_command("getScore", instance_id="b")
                )
                command = await receive(b)
                await reply(b, command, {"analysis": {"title": "present"}})
                await explicit_read
                assert client.selected_instance == "a"
                assert client.selected_score == "a-score"

    run(check())


def test_selected_disconnect_never_falls_back_to_only_remaining_instance():
    async def check():
        async with serve(port=0) as broker:
            client = MultiMuseScoreClient(broker.port, autostart=False)
            async with plugin(broker, "a") as a, plugin(broker, "b") as b:
                await client.select_instance("a")
                await a.close()
                result = await client.send_command(
                    "appendMeasure", {"count": 1}
                )
                assert "error" in result
                assert client.selected_instance == "a"
                await assert_no_message(b)
                assert "error" in await client.send_command(
                    "getScore", instance_id="missing"
                )
                assert "error" in await client.send_command(
                    "getScore", instance_id=""
                )
                await assert_no_message(b)

    run(check())


def test_changed_score_requires_reselection_and_preserves_plugin_race_error():
    async def check():
        async with serve(port=0) as broker:
            client = MultiMuseScoreClient(broker.port, autostart=False)
            async with plugin(broker, "a") as a:
                await client.select_instance("a")
                await send(
                    a,
                    {
                        "type": "heartbeat",
                        "score": {
                            "name": "different document",
                            "scoreId": "replacement-score",
                        },
                    },
                )
                assert await receive(a) == {"type": "pong"}
                assert (
                    "changed documents"
                    in (await client.send_command("appendMeasure"))["error"]
                )
                await assert_no_message(a)
                await client.select_instance("a")
                edit = asyncio.create_task(client.send_command("appendMeasure"))
                command = await receive(a)
                assert (
                    command["command"]["expectedScoreId"] == "replacement-score"
                )
                # The document can change after discovery but before the command
                # executes. The QML guard rejects that case; preserve its error.
                error = {
                    "status": "error",
                    "code": "score_changed",
                    "message": "Score changed before execution",
                }
                await send(
                    a,
                    {"type": "response", "id": command["id"], "result": error},
                )
                assert await edit == error

    run(check())


def test_connection_lost_during_write_is_not_replayed():
    async def check():
        async with serve(port=0) as broker:
            client = MultiMuseScoreClient(broker.port, autostart=False)
            async with plugin(broker, "a") as a, plugin(broker, "b") as b:
                await client.select_instance("a")
                edit = asyncio.create_task(client.send_command("appendMeasure"))
                await receive(a)
                await a.close()
                result = await edit
                assert result["error"]["code"] == "instance_disconnected"
                async with plugin(broker, "a") as new:
                    await assert_no_message(new)
                    await assert_no_message(b)

    run(check())


def test_client_timeout_while_queued_does_not_execute_a_delayed_write():
    async def check():
        async with serve(port=0) as broker:
            first = MultiMuseScoreClient(
                broker.port, autostart=False, timeout=2
            )
            second = MultiMuseScoreClient(
                broker.port, autostart=False, timeout=0.08
            )
            async with plugin(broker, "a") as a:
                await first.select_instance("a")
                await second.select_instance("a")
                first_edit = asyncio.create_task(
                    first.send_command("appendMeasure", {"count": 1})
                )
                command = await receive(a)
                # This call times out while the broker still holds the first
                # write's lock. The second write must never reach the plugin.
                result = await second.send_command(
                    "appendMeasure", {"count": 99}
                )
                assert "not retried" in result["error"]
                await reply(a, command, {"success": True})
                assert (await first_edit)["result"]["success"]
                await assert_no_message(a)

    run(check())


def test_no_open_score_can_connect_but_cannot_edit():
    async def check():
        async with serve(port=0) as broker:
            client = MultiMuseScoreClient(broker.port, autostart=False)
            async with plugin(broker, "a") as a:
                await send(a, {"type": "heartbeat", "score": None})
                assert await receive(a) == {"type": "pong"}
                listed = await client.list_instances()
                assert listed["instances"][0]["scoreId"] is None
                await client.select_instance("a")
                assert (
                    "no identified open score"
                    in (await client.send_command("appendMeasure"))["error"]
                )
                await assert_no_message(a)
                ping = asyncio.create_task(client.send_command("ping"))
                command = await receive(a)
                await reply(a, command, "pong")
                assert (await ping)["result"] == "pong"

    run(check())


def test_health_accepts_fragmented_http_response():
    async def check():
        async def respond(reader, writer):
            await reader.readuntil(b"\r\n\r\n")
            body = json.dumps(
                {"service": "musescore-mcp-broker", "version": 1}
            ).encode()
            writer.write(
                f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n\r\n".encode()
            )
            await writer.drain()
            await asyncio.sleep(0.02)
            writer.write(body[:10])
            await writer.drain()
            await asyncio.sleep(0.02)
            writer.write(body[10:])
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        async with await asyncio.start_server(
            respond, "127.0.0.1", 0
        ) as server:
            client = MultiMuseScoreClient(
                server.sockets[0].getsockname()[1], autostart=False
            )
            assert await client._health()

    run(check())


@pytest.mark.parametrize(
    "response",
    [
        b"HTTP/1.1 503 Unavailable\r\nContent-Length: 2\r\n\r\n{}",
        b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}",
        b"HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\nshort",
        b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n[]\n",
    ],
)
def test_incompatible_health_never_starts_another_process(
    response, monkeypatch
):
    def forbidden_spawn(*args, **kwargs):
        pytest.fail("must not start a broker on an occupied incompatible port")

    monkeypatch.setattr(multi_client.subprocess, "Popen", forbidden_spawn)

    async def check():
        async def respond(reader, writer):
            await reader.readuntil(b"\r\n\r\n")
            writer.write(response)
            await writer.drain()
            writer.close()
            await writer.wait_closed()

        async with await asyncio.start_server(
            respond, "127.0.0.1", 0
        ) as server:
            client = MultiMuseScoreClient(server.sockets[0].getsockname()[1])
            with pytest.raises(RuntimeError, match="incompatible"):
                await client.ensure_broker()

    run(check())


def test_autostart_runs_real_broker_and_reuses_it(tmp_path, monkeypatch):
    broker_script = tmp_path / "src" / "bridge" / "broker.py"
    broker_script.parent.mkdir(parents=True)
    shutil.copyfile(
        multi_client.ROOT / "src" / "bridge" / "broker.py", broker_script
    )
    monkeypatch.setattr(multi_client, "ROOT", tmp_path)
    spawned = []
    original_spawn = multi_client.subprocess.Popen

    def capture_spawn(*args, **kwargs):
        process = original_spawn(*args, **kwargs)
        spawned.append(process)
        return process

    monkeypatch.setattr(multi_client.subprocess, "Popen", capture_spawn)
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]

    async def check():
        client = MultiMuseScoreClient(port)
        assert await client.connect()
        assert await client._health()
        assert (await client.list_instances())["count"] == 0
        assert await client.connect()
        assert len(spawned) == 1

    try:
        run(check())
    finally:
        for process in spawned:
            process.terminate()
            process.wait(timeout=5)


def test_upstream_paged_read_is_pinned_to_the_explicit_score():
    from fastmcp import Client

    import server

    async def check():
        async with serve(port=0) as broker:
            client = MultiMuseScoreClient(broker.port, autostart=False)
            async with plugin(broker, "a") as a, plugin(broker, "b") as b:
                await client.select_instance("a")
                async with Client(server.create_server(client)) as mcp:
                    read = asyncio.create_task(
                        mcp.call_tool(
                            "get_score", {"instance_id": "b", "format": "json"}
                        )
                    )
                    bars = await receive(b)
                    assert bars["command"]["action"] == "barNumbers"
                    assert bars["command"]["expectedScoreId"] == "b-score"
                    await reply(
                        b, bars, {"numbers": [1, 2], "excluded": [False, False]}
                    )
                    score = await receive(b)
                    assert score["command"] == {
                        "action": "getScore",
                        "expectedScoreId": "b-score",
                        "params": {"startMeasure": 1, "endMeasure": 2},
                    }
                    await reply(
                        b, score, {"analysis": {"measures": [{"measure": 2}]}}
                    )
                    assert (await read).data["measures"][0]["label"] == "2"
                    assert (
                        client.selected_instance,
                        client.selected_score,
                    ) == ("a", "a-score")
                    await assert_no_message(a)

    run(check())


def test_skill_probe_pings_each_registered_document(monkeypatch):
    probe = (
        Path(__file__).resolve().parents[1]
        / "skills/mcp-musescore/scripts/probe-musescore-bridge.py"
    )
    monkeypatch.setenv("MCP_MUSESCORE_DIR", str(probe.parents[3]))
    monkeypatch.setattr("sys.path", sys.path.copy())
    main = runpy.run_path(str(probe))["main"]

    async def check():
        async with serve(port=0) as broker:
            monkeypatch.setenv("MCP_MUSESCORE_PORT", str(broker.port))
            with pytest.raises(RuntimeError, match="Open a score"):
                await main()
            async with plugin(broker, "a") as a, plugin(broker, "b") as b:
                probe_task = asyncio.create_task(main())
                for target, socket in [("a", a), ("b", b)]:
                    command = await receive(socket)
                    assert command["command"]["action"] == "ping"
                    assert (
                        command["command"]["expectedScoreId"]
                        == target + "-score"
                    )
                    await reply(socket, command, "pong")
                await probe_task

    run(check())


@pytest.mark.parametrize("connected", [True, False])
def test_connect_reports_the_attached_scores(connected):
    import server

    class Attached(MultiMuseScoreClient):
        async def connect(self):
            return True

        async def list_instances(self):
            found = {
                "instance_id": "one",
                "scoreId": "s",
                "name": "piece",
                "title": "Old",
                "numMeasures": 8,
            }
            return {
                "instances": [found] if connected else [],
                "selected_instance_id": None,
            }

        async def send_command(self, action, params=None, *, instance_id=None):
            assert (action, instance_id) == ("getFileInfo", "one")
            info = {"title": "New", "path": "/x/piece.mscz", "modified": True}
            return {"status": "success", "result": info}

    async def call():
        async with Client(server.create_server(Attached())) as client:
            return (await client.call_tool("connect_to_musescore", {})).data

    report = asyncio.run(call())
    assert report["success"] and report["selected_instance_id"] is None
    if not connected:
        assert report["scores"] == [] and "autoConnect" in report["message"]
        return
    assert report["scores"] == [
        {
            "instance_id": "one",
            "name": "piece",
            "title": "New",
            "numMeasures": 8,
            "path": "/x/piece.mscz",
            "modified": True,
        }
    ]
