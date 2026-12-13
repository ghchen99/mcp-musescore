"""Native LetRing tool draft; matching bridge and native smoke are required."""

from typing import Annotated

from fastmcp import FastMCP

from src.tools.pedal_tools import validate_pedal_plan
from src.tools.voices_revision import _selected

from ..client.protocols import CommandClient


def validate_let_ring_plan(plan: dict) -> dict:
    """Same explicit intervals as Pedal; native checks part collisions too."""
    return validate_pedal_plan(plan)


def setup_let_ring_tools(mcp: FastMCP, client: CommandClient) -> None:
    """Register the native let ring spanner tool."""

    @mcp.tool(
        description=(
            "Add actual native LetRing spanners in one undo command to the explicitly selected score. "
            "plan has expected {scoreId,nstaves,nmeasures} and spans [{staff,startTick,endTick,visible?}]. "
            "Staff is zero-based; ticks use the native division. Each explicit [startTick,endTick) "
            "interval creates a playing let ring line with an end hook. Optional visible defaults "
            "true; visible:false hides both the spanner and line while keeping play true. Use a "
            "separate visible instruction for hidden performance spans. Start and end "
            "must coincide with chord/rest on the staff; the end may equal score end. "
            "The first available voice anchors each span. Overlaps with requested or existing "
            "Pedal/LetRing on the same instrument part are rejected, including its other staff. "
            "Adjacent intervals are permitted. Notes, ties, pitch spelling, velocities and "
            "existing spanners are checked unchanged. This creates Element.LET_RING, not a text "
            "label. Playback depends on MuseScore's selected renderer; verify rendered audio. "
            "Does not shorten notes, infer intervals, save or export. Read score before retrying "
            "any uncertain result. Requires matching MuseScore 4.7+ bridge."
        ),
        tags={"notation", "let-ring"},
        annotations={"destructiveHint": True},
    )
    async def apply_let_ring_plan(
        plan: Annotated[
            dict, "Expected score identity and explicit native LetRing spans"
        ],
    ):
        params = validate_let_ring_plan(plan)
        _selected(client, params["expected"])
        return await client.send_command("apply_let_ring_plan", params)
