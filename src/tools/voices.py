"""Position-based polyphonic voice tools, independent of the UI cursor."""

import re
from typing import Annotated, Any, Optional

from fastmcp import FastMCP
from pydantic import Field, StrictBool, StrictInt, StrictStr

from ..client.protocols import CommandClient
from ..client.websocket_client import unwrap_result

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
    "A longer note that starts in the written time is replaced entirely: what remains of it becomes a rest. "
    "A length that no single note can show, such as 5/8, is written as tied notes. "
    "The duration must stay within one measure; existing tuplets or tied notes in the affected "
    "insertion region are rejected. Does not save the file. "
)


PITCH = (
    "MIDI pitch, 0 to 127 (middle C is 60), or a note name that also fixes the spelling, "
    "such as C4, F#3, Cb3 or Bbb2 (middle C is C4; names are sounding pitch)"
)
NOTE_NAME = re.compile(r"([A-G])(##|bb|x|#|b|♯|♭)?(-?\d)")
# Letter: (semitones above C, MuseScore's tonal pitch class of the natural note)
NATURALS = {
    "C": (0, 14),
    "D": (2, 16),
    "E": (4, 18),
    "F": (5, 13),
    "G": (7, 15),
    "A": (9, 17),
    "B": (11, 19),
}
ACCIDENTALS = {
    "": 0,
    "#": 1,
    "♯": 1,
    "##": 2,
    "x": 2,
    "b": -1,
    "♭": -1,
    "bb": -2,
}


def _note(pitch: object) -> dict:
    """Convert a pitch or note name to the plugin's pitch and spelling."""
    if isinstance(pitch, str):
        match = NOTE_NAME.fullmatch(pitch.strip())
        if not match:
            raise ValueError(
                f"{pitch!r} is not a note name such as C4, F#3 or Cb3"
            )
        letter, accidental, octave = match.groups()
        semitones, tpc = NATURALS[letter]
        alter = ACCIDENTALS[accidental or ""]
        midi = 12 * (int(octave) + 1) + semitones + alter
        _integer("pitch", midi, 0, 127)
        return {"pitch": midi, "tpc": tpc + 7 * alter}
    if type(pitch) is not int:
        raise ValueError("pitch must be a MIDI number or a note name")
    _integer("pitch", pitch, 0, 127)
    return {"pitch": pitch}


async def _send(client: CommandClient, action: str, params: dict) -> dict:
    """Send a voice command; a failure is a tool error, not a quiet reply."""
    reply = await client.send_command(action, params)
    unwrap_result(reply)
    return reply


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


def _tie_params(
    staff: int,
    voice: int,
    measure: int,
    offset_ticks: int,
    pitches: list[int] | None,
) -> dict:
    _integer("staff", staff, 0)
    _integer("voice", voice, 1, 4)
    _integer("measure", measure, 1)
    _integer("offset_ticks", offset_ticks, 0)
    params: dict[str, Any] = {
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
    return params


def _event(staff: int, voice: int, event: dict) -> dict:
    """Check one write_voice_notes event and convert it for the plugin."""
    allowed = {"measure", "offset_ticks", "duration", "pitches", "tie"}
    if unknown := set(event) - allowed:
        raise ValueError(f"unknown field {', '.join(sorted(unknown))}")
    if missing := {"measure", "duration", "pitches"} - set(event):
        raise ValueError(f"missing {', '.join(sorted(missing))}")
    position = _position(
        staff,
        voice,
        event["measure"],
        event.get("offset_ticks", 0),
        event["duration"],
    )
    if not isinstance(event["pitches"], list):
        raise ValueError("pitches must be a list; an empty one is a rest")
    notes = [_note(pitch) for pitch in event["pitches"]]
    if len({note["pitch"] for note in notes}) != len(notes):
        raise ValueError("the same pitch is given twice")
    tie = event.get("tie", False)
    if type(tie) is not bool:
        raise ValueError("tie must be true or false")
    if tie and not notes:
        raise ValueError("a rest cannot be tied")
    return {
        "measure": position["measure"],
        "offsetTicks": position["offsetTicks"],
        "duration": position["duration"],
        "notes": notes,
        "tie": tie,
    }


def tie_candidates(measures: list[dict]) -> list[dict]:
    """Find pitches repeated in the directly following chord without a tie.

    Args:
        measures (list[dict]): The measures of a getVoiceContent reply.

    Returns:
        candidates (list[dict]): The add_voice_tie position and pitches of each.
    """
    events = [
        (measure, event)
        for measure in measures
        for event in measure["elements"]
    ]
    found = []
    for (bar, first), (next_bar, second) in zip(events, events[1:]):
        if first["name"] != "Chord" or second["name"] != "Chord":
            continue
        # One tick of tolerance: tuplet durations can round.
        end = first["startTick"] + first["durationTicks"]
        if second["startTick"] > end + 1:
            continue
        following = {note["pitchMidi"] for note in second["notes"]}
        pitches = [
            note["pitchMidi"]
            for note in first["notes"]
            if note["pitchMidi"] in following and not note.get("tieForward")
        ]
        if pitches:
            found.append(
                {
                    "measure": bar["measure"],
                    "offset_ticks": first["startTick"] - bar["startTick"],
                    "pitches": pitches,
                    "next_measure": next_bar["measure"],
                    "crosses_barline": bar["measure"] != next_bar["measure"],
                }
            )
    return found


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
        return await _send(
            client,
            "getVoiceContent",
            _range(staff, voice, first_measure, last_measure),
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
        return await _send(
            client,
            "createVoice",
            _range(staff, voice, first_measure, last_measure),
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
        return await _send(
            client,
            "clearVoice",
            _range(staff, voice, first_measure, last_measure),
        )

    @mcp.tool(
        description=(
            "Write a note into a specified polyphonic voice (1–4) of a staff (0-based). "
            + WRITE_RULES
            + "Set add_to_chord=true only to add a pitch to a chord starting at this exact "
            "position with the same duration; false writes a new note. Other voices are preserved. "
            "For more than a few notes use write_voice_notes: whole chords and bars in one call."
        ),
        tags={"voices", "notes"},
        annotations={"destructiveHint": True},
    )
    async def add_voice_note(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        measure: Annotated[StrictInt, Field(description=MEASURE)],
        pitch: Annotated[StrictInt | StrictStr, Field(description=PITCH)],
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
        params.update(_note(pitch), addToChord=add_to_chord)
        return await _send(client, "addVoiceNote", params)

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
        return await _send(
            client,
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
        params = _tie_params(staff, voice, measure, offset_ticks, pitches)
        return await _send(client, "addVoiceTie", params)

    @mcp.tool(
        description=(
            "Write many notes, chords and rests into one polyphonic voice (1–4) of a staff (0-based) in one call "
            "and one undo step: the fast way to enter whole bars. Each event replaces what the voice has in its "
            "time, also the rest of a longer note that starts there; everything else stays. If any event is not "
            "possible, nothing is written. Events may be in any order and in several measures, but may not "
            "overlap or cross a barline: for a note held over the barline write two events and set tie on the "
            "first. A length no single note can show (5/8) becomes tied notes. Existing tuplets or tied notes in "
            "the written time are rejected. A tie covers the pitches that are in both chords; partialTies in the "
            "reply lists events where some were not. Ties select the tied notes. Example events: "
            '[{"measure": 5, "duration": {"numerator": 1, "denominator": 2}, "pitches": ["Db4", "F4", 68]}, '
            '{"measure": 5, "offset_ticks": 960, "duration": {"numerator": 1, "denominator": 2}, '
            '"pitches": [65], "tie": true}]. Does not save the file.'
        ),
        tags={"voices", "notes"},
        annotations={"destructiveHint": True},
    )
    async def write_voice_notes(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        events: Annotated[
            list[dict[str, Any]],
            Field(
                description=(
                    "1 to 500 events: measure (1-based), offset_ticks (default 0; 480 per quarter note), duration "
                    '{"numerator", "denominator"}, pitches (MIDI numbers or note names such as "Cb3"; [] is a rest) '
                    "and tie (default false: tie every pitch that is also in the directly following chord)"
                )
            ),
        ],
    ):
        _integer("staff", staff, 0)
        _integer("voice", voice, 1, 4)
        if not 1 <= len(events) <= 500:
            raise ValueError("events must contain 1 to 500 entries")
        sent = []
        for index, event in enumerate(events):
            try:
                sent.append(_event(staff, voice, event))
            except ValueError as exc:
                raise ValueError(f"events[{index}]: {exc}") from exc
        return await _send(
            client,
            "writeVoiceNotes",
            {"staff": staff, "voice": voice, "events": sent},
        )

    @mcp.tool(
        description=(
            "Turn part of a measure into rests in one polyphonic voice (1–4) of a staff (0-based). Chords that "
            "start in the range are removed entirely, also when they last longer; a chord held into the range is "
            "shortened to end where the range starts. Rejects tuplets and tied notes (use remove_voice_tie "
            "first). Other voices are preserved. One undo step. For whole measures use clear_voice. Does not "
            "save the file."
        ),
        tags={"voices", "notes"},
        annotations={"destructiveHint": True},
    )
    async def clear_voice_range(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        measure: Annotated[StrictInt, Field(description=MEASURE)],
        duration: Annotated[dict, DURATION],
        offset_ticks: Annotated[
            StrictInt,
            Field(
                description="Start of the range from the measure start, >=0; 480 ticks per quarter note"
            ),
        ] = 0,
    ):
        return await _send(
            client,
            "clearVoiceRange",
            _position(staff, voice, measure, offset_ticks, duration),
        )

    @mcp.tool(
        description=(
            "Remove the ties that start at the chord at an exact position in a polyphonic voice (1–4) of a staff "
            "(0-based). The notes stay. Without pitches, removes every tie of that chord. Only for ties inside the "
            "voice: one that ends in another voice is refused. One undo step. Does not save the file."
        ),
        tags={"voices", "notes"},
        annotations={"destructiveHint": True},
    )
    async def remove_voice_tie(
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
                description="MIDI pitches to untie, 0 to 127; omit for every tie"
            ),
        ] = None,
    ):
        return await _send(
            client,
            "removeVoiceTie",
            _tie_params(staff, voice, measure, offset_ticks, pitches),
        )

    @mcp.tool(
        description=(
            "List where a polyphonic voice (1–4) of a staff (0-based) repeats a pitch in the directly following "
            "chord without a tie, so that you can choose which notes are held and tie those with add_voice_tie. "
            "A repeated pitch is often meant to be struck again: do not tie every candidate. By default lists "
            "only places where the two chords are on either side of a barline. Does not edit the score."
        ),
        tags={"voices", "score"},
        annotations={"readOnlyHint": True},
    )
    async def find_voice_tie_candidates(
        staff: Annotated[StrictInt, Field(description=STAFF)],
        voice: Annotated[StrictInt, Field(description=VOICE)],
        first_measure: Annotated[
            StrictInt,
            Field(description="First measure where a tie may start, 1-based"),
        ] = 1,
        last_measure: Annotated[
            Optional[StrictInt],
            Field(
                description="Last measure where a tie may start, 1-based; omit for score end"
            ),
        ] = None,
        barlines_only: Annotated[
            StrictBool,
            Field(description="Only list ties that would cross a barline"),
        ] = True,
    ):
        _range(staff, voice, first_measure, last_measure)
        # Through the score end: a tie may lead into the bar after last_measure.
        content = unwrap_result(
            await client.send_command(
                "getVoiceContent", _range(staff, voice, first_measure, None)
            )
        )
        candidates = [
            found
            for found in tie_candidates(content["measures"])
            if (last_measure is None or found["measure"] <= last_measure)
            and (found["crosses_barline"] or not barlines_only)
        ]
        return {
            "success": True,
            "staff": staff,
            "voice": voice,
            "count": len(candidates),
            "candidates": candidates,
        }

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
        return await _send(client, "exchangeVoices", params)
