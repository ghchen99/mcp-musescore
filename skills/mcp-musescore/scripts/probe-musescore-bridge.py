#!/usr/bin/env python3
"""Ping every connected score through the multi-score broker."""

import asyncio
import os
import sys
from pathlib import Path

# The skill can be installed separately from its configured checkout.
sys.path.insert(0, os.environ.get("MCP_MUSESCORE_DIR") or str(Path.cwd()))
from src.client.multi_client import MultiMuseScoreClient


async def main() -> None:
    """Verify broker discovery and a read-only round trip for each instance."""
    port = int(os.environ.get("MCP_MUSESCORE_PORT", "8766"))
    client = MultiMuseScoreClient(port, autostart=False)
    listing = await client.list_instances()
    if "error" in listing:
        raise RuntimeError(listing["error"])
    if not listing["instances"]:
        raise RuntimeError("Open a score and start its bridge in the MCP tab.")
    for instance in listing["instances"]:
        target = instance["instance_id"]
        response = await client.send_command("ping", instance_id=target)
        if (
            response.get("status") != "success"
            or response.get("result") != "pong"
        ):
            raise RuntimeError(
                f"Unexpected response from {target}: {response!r}"
            )
        print(f"MuseScore bridge OK: {target}")


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except Exception as exc:
        print(f"MuseScore bridge check failed: {exc}", file=sys.stderr)
        raise SystemExit(1)
