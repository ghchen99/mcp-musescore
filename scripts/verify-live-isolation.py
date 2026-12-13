"""Reversible integration check, restricted to the named disposable probes."""

import asyncio
import json
import sys
from pathlib import Path

from fastmcp import Client
from fastmcp.client.transports import StdioTransport


async def main() -> None:
    """Check that targeting one document leaves other scores unchanged."""
    root = Path(__file__).resolve().parents[1]
    transport = StdioTransport(
        command=sys.executable,
        args=["-X", "utf8", str(root / "server.py")],
        keep_alive=False,
        log_file=root / ".runtime/verify-isolation-mcp.log",
    )
    report = {}
    async with Client(transport, timeout=45) as mcp:
        report["tools"] = len(await mcp.list_tools())
        listing = (await mcp.call_tool("list_musescore_instances", {})).data
        instances = listing["instances"]
        targets = {}
        for name, title in [
            ("MCP-auto-B.musicxml", "MCP Auto B"),
            ("MCP-auto-C.musicxml", "MCP Auto C"),
        ]:
            matches = [
                s
                for s in instances
                if s["name"] == name and s["title"] == title
            ]
            assert len(matches) == 1, (
                f"Expected exactly one disposable probe: {name}"
            )
            targets[title] = matches[0]["instance_id"]

        async def read(instance_id: str) -> dict:
            return (
                await mcp.call_tool(
                    "get_score", {"instance_id": instance_id, "format": "json"}
                )
            ).data

        b, c = targets.values()
        before_b, before_c = await asyncio.gather(read(b), read(c))
        assert (before_b["numMeasures"], before_c["numMeasures"]) == (2, 3)
        report["before"] = {"B": 2, "C": 3}
        selection = (
            await mcp.call_tool("select_musescore_instance", {"instance_id": b})
        ).data
        report["selection"] = selection
        # Reading C must not change the selected editing target B.
        await read(c)
        changed = False
        try:
            result = (await mcp.call_tool("append_measure", {"count": 1})).data
            assert result["success"], result
            changed = True
            after_b, after_c = await asyncio.gather(read(b), read(c))
            report["after_append"] = {
                "B": after_b["numMeasures"],
                "C": after_c["numMeasures"],
            }
            assert after_b["numMeasures"] == 3
            assert after_c == before_c, "Unselected score changed"
        finally:
            if changed:
                undo = (await mcp.call_tool("undo", {})).data
                assert undo["success"], undo
        final_b, final_c = await asyncio.gather(read(b), read(c))
        assert final_b == before_b and final_c == before_c, (
            "Undo did not restore probes"
        )
        report["after_undo"] = {
            "B": final_b["numMeasures"],
            "C": final_c["numMeasures"],
        }
        report["passed"] = True
    (root / ".runtime/live-isolation.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    print(json.dumps(report, ensure_ascii=False, indent=2))


asyncio.run(main())
