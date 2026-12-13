"""Local draft of a native, score-bound staff-text insertion tool.

Only visible plain text is configured. This does not create a sustain pedal,
let-ring spanner, controller event, channel change, or playback instruction. The
matching QML bridge must be smoke-tested in MuseScore before production.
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
    _text,
)

from ..client.protocols import CommandClient

MAX_STAFF_TEXTS = 1024
MAX_TEXT_LENGTH = 256


def validate_staff_text_plan(plan: dict) -> dict:
    """Validate explicit staff/tick/plain-text labels before native dispatch."""
    _object(plan, "plan", ("expected", "texts"))
    expected = _expected(plan["expected"])
    result, seen = [], set()
    for i, item in enumerate(
        _list(plan["texts"], "texts", maximum=MAX_STAFF_TEXTS)
    ):
        label = f"texts[{i}]"
        _object(item, label, ("staff", "startTick", "text"))
        staff = _int(
            item["staff"], label + ".staff", 0, expected["nstaves"] - 1
        )
        tick = _int(item["startTick"], label + ".startTick", 0, MAX_TICKS - 1)
        value = _text(item["text"], label + ".text", MAX_TEXT_LENGTH)
        if value != value.strip() or not value.strip():
            raise ValueError(
                f"{label}.text must be trimmed, nonblank plain text"
            )
        if any(char in value for char in "<>&") or any(
            ord(char) == 127 for char in value
        ):
            raise ValueError(
                f"{label}.text must be plain text without XML markup characters or controls"
            )
        key = (staff, tick, value)
        if key in seen:
            raise ValueError(
                f"{label} repeats the same text on the same staff and tick"
            )
        seen.add(key)
        result.append({"staff": staff, "startTick": tick, "text": value})
    result.sort(
        key=lambda item: (item["staff"], item["startTick"], item["text"])
    )
    return {"expected": expected, "texts": result}


def setup_staff_text_tools(mcp: FastMCP, client: CommandClient) -> None:
    """Register the local extension against an explicitly selected score."""

    @mcp.tool(
        description=(
            "Insert visible native staff text as a single undo transaction in the explicitly "
            "selected MuseScore score. plan has expected {scoreId,nstaves,nmeasures} and "
            "texts [{staff,startTick,text}]. Staff is zero-based; startTick is the native tick "
            "of an existing chord/rest on that staff. Text is a trimmed nonblank plain string "
            "of at most 256 characters; XML markup characters <, > and & and control characters "
            "are rejected. Examples: Ped. sim., let ring. Duplicate labels at the same staff "
            "and tick, including another voice, are rejected. The native bridge returns the "
            "actual text, track and parent segment tick and checks notes, ties, velocities, "
            "rests, existing annotations and spanners remain unchanged. Requires the matching "
            "MuseScore 4.7+ bridge. Staff text is a displayed instruction: it does not apply "
            "pedal or let-ring playback. Does not save or export. Never retry an uncertain "
            "edit before reading the score."
        ),
        tags={"notation", "text"},
        annotations={"destructiveHint": True},
    )
    async def apply_staff_text_plan(
        plan: Annotated[
            dict,
            "Expected score identity and explicit staff/tick/plain-text labels",
        ],
    ):
        params = validate_staff_text_plan(plan)
        _selected(client, params["expected"])
        return await client.send_command("apply_staff_text_plan", params)
