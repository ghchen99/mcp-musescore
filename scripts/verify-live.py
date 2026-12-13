"""Read real open scores through the same stdio MCP command used by Codex."""

import asyncio
import json
import sys
from pathlib import Path

from fastmcp import Client
from fastmcp.client.transports import StdioTransport


async def main() -> None:
    """Read open scores using the configured stdio transport."""
    root = Path(__file__).resolve().parents[1]
    (root / ".runtime").mkdir(exist_ok=True)
    transport = StdioTransport(
        command=sys.executable,
        args=["-X", "utf8", str(root / "server.py")],
        keep_alive=False,
        log_file=root / ".runtime/verify-mcp.log",
    )
    async with Client(transport, timeout=45) as mcp:
        result = await mcp.call_tool("list_musescore_instances", {})
        listing = result.data
        print(json.dumps(listing, ensure_ascii=False))
        if "error" in listing:
            raise RuntimeError(str(listing["error"]))
        for instance in listing["instances"]:
            result = await mcp.call_tool(
                "get_score",
                {"instance_id": instance["instance_id"], "format": "json"},
            )
            analysis = result.data
            print(
                json.dumps(
                    {
                        "instance_id": instance["instance_id"],
                        "name": instance.get("name"),
                        "title": analysis.get("title"),
                        "numMeasures": analysis.get("numMeasures"),
                        "nstaves": len(analysis.get("staves", [])),
                        "error": analysis.get("error")
                        or analysis.get("message"),
                    },
                    ensure_ascii=False,
                )
            )


asyncio.run(main())
