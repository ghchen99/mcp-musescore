"""Position-based polyphonic voice tools, independent of the UI cursor."""

from typing import Annotated, Optional

from fastmcp import FastMCP
from pydantic import Field, StrictBool, StrictInt

from ..client.protocols import CommandClient

STAFF = "Staff index, 0-based; piano has separate right- and left-hand staves"
VOICE = "Polyphonic voice number, 1 to 4 in the same staff (not a separate instrument)"
MEASURE = (
    "Measure number, 1-based, counting measures from the start of the score"
)
DURATION = (
    'Positive duration as {"numerator": int, "denominator": int}; '
    "1/4 is a quarter note. Use a power-of-two denominator and whole ticks "
    "at 480 ticks per quarter; maximum 4 whole notes. Must fit within this measure."
)
WRITE_RULES = (
    "Use get_voice_content first: writing replaces content at that time in the specified voice. "
    "Positions are explicit and independent of UI selection. "
    "The duration must stay within one measure; existing tuplets or tied notes in the affected "
    "insertion region are rejected. Does not save the file. "
)


def _integer(
    name: str, value: object, minimum: int, maximum: int | None = None
) -> None:
    if (
        type(value) is not int
        or value < minimum
        or (maximum is not None and value > maximum)
    ):
        limit = (
            f"{minimum} to {maximum}"
            if maximum is not None
            else f"at least {minimum}"
        )
        raise ValueError(f"{name} must be an integer {limit}")


def _range(
    staff: int, voice: int, first_measure: int, last_measure: int | None
) -> dict:
    _integer("staff", staff, 0)
    _integer("voice", voice, 1, 4)
    _integer("first_measure", first_measure, 1)
    params = {"staff": staff, "voice": voice, "firstMeasure": first_measure}
    if last_measure is not None:
        _integer("last_measure", last_measure, first_measure)
        params["lastMeasure"] = last_measure
    return params


def _position(
    staff: int, voice: int, measure: int, offset_ticks: int, duration: dict
) -> dict:
    _integer("staff", staff, 0)
    _integer("voice", voice, 1, 4)
    _integer("measure", measure, 1)
    _integer("offset_ticks", offset_ticks, 0)
    if not isinstance(duration, dict) or set(duration) != {
        "numerator",
        "denominator",
    }:
        raise ValueError(
            "duration must contain exactly numerator and denominator"
        )
    numerator, denominator = duration["numerator"], duration["denominator"]
    _integer("duration.numerator", numerator, 1)
    _integer("duration.denominator", denominator, 1)
    if (
        denominator & (denominator - 1)
        or 1920 * numerator % denominator
        or numerator > 4 * denominator
    ):
        raise ValueError(
            "duration requires a power-of-two denominator, whole ticks at 480 per quarter, and at most 4 whole notes"
        )
    return {
        "staff": staff,
        "voice": voice,
        "measure": measure,
        "offsetTicks": offset_ticks,
        "duration": dict(duration),
    }


def setup_voice_tools(mcp: FastMCP, client: CommandClient) -> None:
    """Register operations on voices 1–4 of a selected score's staff."""

    @mcp.tool(
        description=(
            "Read notes, chords, rests, and timing for one polyphonic voice (1–4) in a staff (0-based). "
            "Read this before writing voice content. Measure numbers are 1-based; omitted last_measure "
            "includes the rest of the score. Independent of UI selection and does not edit the score."
        ),
        tags={"voices", "score"},
        annotations={"readOnlyHint": True},
    )
    async def get_voice_content(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        first_measure: Annotated[
            StrictInt, Field(description="First included measure, 1-based")
        ] = 1,
        last_measure: Annotated[
            Optional[StrictInt],
            Field(
                description="Last included measure, 1-based; omit for score end"
            ),
        ] = None,
    ):
        return await client.send_command(
            "getVoiceContent", _range(staff, voice, first_measure, last_measure)
        )

    @mcp.tool(
        description=(
            "Activate an existing polyphonic voice slot (1–4) in a staff (0-based) over an inclusive "
            "whole-measure range by inserting whole-measure rests only in empty measures of that voice. "
            "Preserves all already occupied measures and other voices. The four voice slots are fixed; "
            "this cannot create a fifth voice. Use get_voice_content first. Measure numbers are 1-based; "
            "omitted last_measure includes the rest of the score. Occupied measures containing tuplets "
            "or tied notes are skipped without modification. Independent of UI selection. Does not save the file."
        ),
        tags={"voices"},
        annotations={"destructiveHint": False},
    )
    async def create_voice(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        first_measure: Annotated[
            StrictInt,
            Field(description="First included whole measure, 1-based"),
        ] = 1,
        last_measure: Annotated[
            Optional[StrictInt],
            Field(
                description="Last included whole measure, 1-based; omit for score end"
            ),
        ] = None,
    ):
        return await client.send_command(
            "createVoice", _range(staff, voice, first_measure, last_measure)
        )

    @mcp.tool(
        description=(
            "Clear all content from a polyphonic voice (1–4) in a staff (0-based) over an inclusive "
            "whole-measure range. Use get_voice_content first: this removes the selected voice's content. "
            "Voice 1 retains necessary whole-measure rests; voices 2–4 become inactive in cleared "
            "measures when no content remains. The fixed voice slot remains available for later use. "
            "Other voices are preserved. Measure numbers are 1-based; omitted last_measure includes "
            "the rest of the score. Rejects tuplets or tied notes in the selected voice and range. "
            "Independent of UI selection. Does not save the file."
        ),
        tags={"voices"},
        annotations={"destructiveHint": True},
    )
    async def clear_voice(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        first_measure: Annotated[
            StrictInt,
            Field(description="First included whole measure, 1-based"),
        ] = 1,
        last_measure: Annotated[
            Optional[StrictInt],
            Field(
                description="Last included whole measure, 1-based; omit for score end"
            ),
        ] = None,
    ):
        return await client.send_command(
            "clearVoice", _range(staff, voice, first_measure, last_measure)
        )

    @mcp.tool(
        description=(
            "Write a note into a specified polyphonic voice (1–4) of a staff (0-based). "
            + WRITE_RULES
            + "Set add_to_chord=true only to add a pitch to a chord starting at this exact "
            "position with the same duration; false writes a new note. Other voices are preserved."
        ),
        tags={"voices", "notes"},
        annotations={"destructiveHint": True},
    )
    async def add_voice_note(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        measure: Annotated[StrictInt, Field(description=MEASURE)],
        pitch: Annotated[
            StrictInt, Field(description="MIDI pitch, 0 to 127; middle C is 60")
        ],
        offset_ticks: Annotated[
            StrictInt,
            Field(
                description="Offset from the measure start, >=0; 480 ticks per quarter note"
            ),
        ] = 0,
        duration: Annotated[dict, DURATION] = {
            "numerator": 1,
            "denominator": 4,
        },
        add_to_chord: Annotated[
            StrictBool,
            Field(
                description="Add a pitch to an existing chord with exactly matching start and duration"
            ),
        ] = False,
    ):
        params = _position(staff, voice, measure, offset_ticks, duration)
        _integer("pitch", pitch, 0, 127)
        params.update(pitch=pitch, addToChord=add_to_chord)
        return await client.send_command("addVoiceNote", params)

    @mcp.tool(
        description=(
            "Write a rest into a specified polyphonic voice (1–4) of a staff (0-based). "
            + WRITE_RULES
            + "Other voices are preserved."
        ),
        tags={"voices", "notes"},
        annotations={"destructiveHint": True},
    )
    async def add_voice_rest(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        measure: Annotated[StrictInt, Field(description=MEASURE)],
        offset_ticks: Annotated[
            StrictInt,
            Field(
                description="Offset from the measure start, >=0; 480 ticks per quarter note"
            ),
        ] = 0,
        duration: Annotated[dict, DURATION] = {
            "numerator": 1,
            "denominator": 4,
        },
    ):
        return await client.send_command(
            "addVoiceRest",
            _position(staff, voice, measure, offset_ticks, duration),
        )

    @mcp.tool(
        description=(
            "Tie the note or chord at an exact position in a polyphonic voice (1–4) of a staff (0-based) to "
            "the same pitches in the directly following chord of the same staff and voice, also across a "
            "barline. Both chords must already exist: this writes no notes and changes no durations. "
            "Without pitches, ties every pitch that is in both chords. Returns tiedPitches, alreadyTied and "
            "skippedPitches (not in both chords), plus the next chord's nextMeasure and nextOffsetTicks for a "
            "tie chain; an error leaves the score unchanged. Write all notes first: the voice writing tools "
            "reject tied notes. Use get_voice_content first. The position does not depend on the UI "
            "selection, but the tied notes are selected afterwards. Does not save the file."
        ),
        tags={"voices", "notes"},
        annotations={"destructiveHint": False},
    )
    async def add_voice_tie(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        measure: Annotated[
            StrictInt,
            Field(description=MEASURE + "; the bar where the tie starts"),
        ],
        offset_ticks: Annotated[
            StrictInt,
            Field(
                description="Offset of the first chord's onset from the measure start, >=0; 480 ticks per quarter note"
            ),
        ] = 0,
        pitches: Annotated[
            Optional[list[StrictInt]],
            Field(
                description="MIDI pitches to tie, 0 to 127; omit to tie every pitch that is in both chords"
            ),
        ] = None,
    ):
        _integer("staff", staff, 0)
        _integer("voice", voice, 1, 4)
        _integer("measure", measure, 1)
        _integer("offset_ticks", offset_ticks, 0)
        params = {
            "staff": staff,
            "voice": voice,
            "measure": measure,
            "offsetTicks": offset_ticks,
        }
        if pitches is not None:
            if not pitches:
                raise ValueError("pitches must not be empty; omit it instead")
            for pitch in pitches:
                _integer("pitches", pitch, 0, 127)
            params["pitches"] = pitches
        return await client.send_command("addVoiceTie", params)

    @mcp.tool(
        description=(
            "Exchange two different polyphonic voices (1–4) within a staff (0-based) over an inclusive "
            "measure range. Use get_voice_content first. Positions do not depend on UI selection; "
            "omitting last_measure includes the rest of the score. Does not save the file."
        ),
        tags={"voices"},
        annotations={"destructiveHint": True},
    )
    async def exchange_voices(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice_a: Annotated[
            StrictInt,
            Field(description="First polyphonic voice to exchange, 1 to 4"),
        ],
        voice_b: Annotated[
            StrictInt,
            Field(
                description="Second, different polyphonic voice to exchange, 1 to 4"
            ),
        ],
        first_measure: Annotated[
            StrictInt, Field(description="First included measure, 1-based")
        ] = 1,
        last_measure: Annotated[
            Optional[StrictInt],
            Field(
                description="Last included measure, 1-based; omit for score end"
            ),
        ] = None,
    ):
        params = _range(staff, voice_a, first_measure, last_measure)
        _integer("voice_b", voice_b, 1, 4)
        if voice_a == voice_b:
            raise ValueError("voice_a and voice_b must be different")
        del params["voice"]
        params.update(voiceA=voice_a, voiceB=voice_b)
        return await client.send_command("exchangeVoices", params)
