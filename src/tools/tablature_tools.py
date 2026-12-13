"""Validated native MuseScore tablature tools. Draft; native smoke required."""

from typing import Annotated, Optional

from fastmcp import FastMCP

from src.tools.voices_revision import (
    _expected,
    _int,
    _list,
    _object,
    _selected,
    _text,
)

from ..client.protocols import CommandClient


def validate_tab_staves(staves: list | None) -> dict:
    """Validate and sort the optional set of tablature staff indices."""
    if staves is None:
        return {}
    _list(staves, "staves", maximum=256)
    for staff in staves:
        _int(staff, "staff", 0, 255)
    if len(set(staves)) != len(staves):
        raise ValueError("Duplicate staff")
    return {"staves": sorted(staves)}


def validate_tablature_plan(plan: dict) -> dict:
    """Check score identity, staff settings and note assignments."""
    _object(plan, "plan", ("expected", "staves", "notes"))
    expected = _expected(plan["expected"], revision=True)
    _list(plan["staves"], "staves", maximum=256)
    staves = []
    seen = set()
    for item in plan["staves"]:
        _object(
            item,
            "staff",
            (
                "staff",
                "staffTypeId",
                "expectedInstrumentId",
                "expectedRawTuning",
                "expectedTransposeChromatic",
                "expectedEffectiveTuning",
            ),
            ("replaceInstrumentId",),
        )
        staff = _int(item["staff"], "staff", 0, expected["nstaves"] - 1)
        if staff in seen:
            raise ValueError("Duplicate target staff")
        seen.add(staff)
        if type(item["staffTypeId"]) is not int or item["staffTypeId"] not in (
            6,
            7,
        ):
            raise ValueError(
                "Only six-string common/full TAB presets are supported"
            )
        _text(item["expectedInstrumentId"], "expectedInstrumentId")
        _int(
            item["expectedTransposeChromatic"],
            "expectedTransposeChromatic",
            -48,
            48,
        )
        for field in ("expectedRawTuning", "expectedEffectiveTuning"):
            _list(item[field], field, minimum=6, maximum=6)
            for pitch in item[field]:
                _int(pitch, field, 0, 127)
        if (
            "replaceInstrumentId" in item
            and item["replaceInstrumentId"] != "guitar-nylon"
        ):
            raise ValueError(
                "Only standard guitar-nylon calibration is supported"
            )
        staves.append(dict(item))
    _list(plan["notes"], "notes", maximum=200_000)
    notes = []
    seen_notes = set()
    for n in plan["notes"]:
        _object(
            n, "note", ("staff", "voice", "tick", "pitch", "string", "fret")
        )
        _int(n["staff"], "note.staff", 0, expected["nstaves"] - 1)
        _int(n["voice"], "note.voice", 0, 3)
        _int(n["tick"], "note.tick", 0, expected["endTick"] - 1)
        _int(n["pitch"], "note.pitch", 0, 127)
        _int(n["string"], "note.string", 0, 5)
        _int(n["fret"], "note.fret", 0, 24)
        key = tuple(n[k] for k in ("staff", "voice", "tick", "pitch"))
        if n["staff"] not in seen or key in seen_notes:
            raise ValueError("Unknown target staff or duplicate note")
        seen_notes.add(key)
        notes.append(dict(n))
    return {"expected": expected, "staves": staves, "notes": notes}


def setup_tablature_tools(mcp: FastMCP, client: CommandClient) -> None:
    """Register tools for inspecting and editing tablature."""

    @mcp.tool(
        description=(
            "Read native staff type, raw/effective string tuning, transposition, MIDI channel "
            "metadata and every note's string/fret in explicitly selected MuseScore score. "
            "Read-only. staves is an optional list of zero-based staff numbers. The sourceFingerprint "
            "covers all score tracks; notes covers requested staves. rawTuning is low to high, "
            "note.string is zero-based high to low. Effective tuning adds instrument transposition."
        ),
        tags={"notation", "tablature"},
        annotations={"readOnlyHint": True},
    )
    async def read_tablature_state(
        staves: Annotated[
            Optional[list[int]], "Zero-based staff indexes"
        ] = None,
    ):
        return await client.send_command(
            "read_tablature_state", validate_tab_staves(staves)
        )

    @mcp.tool(
        description=(
            "Convert explicit existing staves to native six-string TAB and assign every notehead's "
            "explicit string/fret in one undo command. StaffTypeId 6=common,7=full. Read notation "
            "and tablature state first; expected binds score identity and all-score fingerprint. "
            "notes must cover all target staves including tie continuations, and use zero-based "
            "staff/voice/string indexes (string0 is high E). All note pitches, timing, ties, spelling, "
            "velocities, rests, spanners and annotations are verified unchanged. Optional explicit "
            "replaceInstrumentId='guitar-nylon' calibrates invalid imported string tuning, preserving "
            "visible names and channels but its mixer partName becomes the template name. "
            "No audio/timing or string tuning is inferred. Rejects capos, instrument changes, "
            "ottavas, out-of-range frets and simultaneous string collisions. Does not save. "
            "Always read back after completion; never retry a mutation with unknown outcome."
        ),
        tags={"notation", "tablature"},
        annotations={"destructiveHint": True},
    )
    async def apply_tablature_plan(
        plan: Annotated[
            dict,
            "Fingerprint-bound staff conversion and complete note fingering plan",
        ],
    ):
        params = validate_tablature_plan(plan)
        _selected(client, params["expected"])
        return await client.send_command("apply_tablature_plan", params)
