"""Draft native sustain-pedal tool; requires the matching QML bridge.

This file is staged locally only. MuseScore 4.7 introduced score.spanners.
Python validation and mocked JavaScript checks do not establish native runtime
compatibility: smoke-test on a disposable score before using an actual score.
"""

from typing import Annotated

from fastmcp import FastMCP

from src.tools.voices_revision import (
    MAX_TICKS,
    _expected,
    _int,
    _list,
    _object,
    _selected,
)

from ..client.protocols import CommandClient

MAX_PEDAL_SPANS = 8192


def validate_pedal_plan(plan: dict) -> dict:
    """Validate explicit, half-open pedal intervals without guessing harmony.

    The native bridge additionally binds staff to its real part, rejects
    overlaps across staves of that part and with existing pedal markings, checks
    score bounds, and verifies every notation event remains unchanged.
    """
    _object(plan, "plan", ("expected", "spans"))
    expected = _expected(plan["expected"])
    spans, seen = [], set()
    for i, span in enumerate(
        _list(plan["spans"], "spans", maximum=MAX_PEDAL_SPANS)
    ):
        label = f"spans[{i}]"
        _object(span, label, ("staff", "startTick", "endTick"), ("visible",))
        staff = _int(
            span["staff"], label + ".staff", 0, expected["nstaves"] - 1
        )
        start = _int(span["startTick"], label + ".startTick", 0, MAX_TICKS - 1)
        end = _int(span["endTick"], label + ".endTick", 1, MAX_TICKS)
        if end <= start:
            raise ValueError(f"{label}.endTick must be greater than startTick")
        key = (staff, start, end)
        if key in seen:
            raise ValueError(f"{label} duplicates a pedal span")
        seen.add(key)
        normalized = {"staff": staff, "startTick": start, "endTick": end}
        if "visible" in span:
            if type(span["visible"]) is not bool:
                raise ValueError(f"{label}.visible must be a boolean")
            normalized["visible"] = span["visible"]
        spans.append(normalized)
    spans.sort(
        key=lambda item: (item["staff"], item["startTick"], item["endTick"])
    )
    for previous, current in zip(spans, spans[1:]):
        if (
            previous["staff"] == current["staff"]
            and current["startTick"] < previous["endTick"]
        ):
            raise ValueError(
                "spans overlap on the same staff; adjacent lift/re-pedal intervals are allowed"
            )
    return {"expected": expected, "spans": spans}


def setup_pedal_tools(mcp: FastMCP, client: CommandClient) -> None:
    """Register a score-bound pedal edit with no file writes or auto-retry."""

    @mcp.tool(
        description=(
            "Add explicit native sustain-pedal lines as one undo step in the selected score. "
            "plan has expected {scoreId,nstaves,nmeasures} and spans [{staff,startTick,endTick,visible?}]. "
            "Staff indices are zero-based; ticks use the score's native division. Each interval "
            "is [startTick,endTick): pedal-down at start and lift at end. Start must coincide "
            "with an existing chord/rest on that staff; end must match a chord/rest there "
            "or the exact end of the score. Native checks reject score bounds "
            "and any overlap with another requested or existing Pedal on the same instrument "
            "part, including its other stave. Adjacent intervals are allowed. Standard visible "
            "Ped. lines with release hooks are added. Optional visible is a boolean, default true; "
            "false hides both the spanner and its line while leaving play true for playback. "
            "Provide a separate visible instruction when hiding performance spans. Notes, ties and velocities are preserved "
            "and checked. Requires the matching MuseScore 4.7+ bridge. Does not shorten notes, "
            "infer pedal from long ties, export, or save. Never retry uncertain results before "
            "reading the score."
        ),
        tags={"notation", "pedal"},
        annotations={"destructiveHint": True},
    )
    async def apply_pedal_plan(
        plan: Annotated[
            dict,
            "Explicit pedal intervals with expected selected score identity",
        ],
    ):
        params = validate_pedal_plan(plan)
        _selected(client, params["expected"])
        return await client.send_command("apply_pedal_plan", params)
