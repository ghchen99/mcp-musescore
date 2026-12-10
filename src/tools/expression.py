"""Expression markings: slurs, hairpins, fermatas and dynamics."""

from typing import Annotated, List, Literal, Optional

from fastmcp import FastMCP

from ..bars import BAR_HELP, Bar, bar_numbers, send
from ..client import MuseScoreClient
from .formatting import END_BEAT_HELP, bar_range, beat_params

POSITION_BEAT_HELP = (
    "Beat in the bar (1-based; fractions allowed, e.g. 2.5 for the 'and' of 2). A beat is the time "
    "signature's denominator: a quarter in 4/4, an eighth in 6/8. The note starting there, or else the "
    "one still sounding then."
)
END_NOTE_HELP = "Beat of the last note in end_measure (same rules as start_beat). Defaults to the last note of the bar."
VOICE_HELP = "Voice, 0-based (0 = voice 1, 1 = voice 2, ...)"
STAFF_HELP = "Staff, 0-based (in a choir score: 0 = top staff, e.g. soprano)"

Kind = Literal["slurs", "hairpins", "fermatas", "dynamics", "lines"]


def setup_expression_tools(mcp: FastMCP, client: MuseScoreClient) -> None:
    """Register the slur, hairpin, fermata and dynamic tools.

    Args:
        mcp (FastMCP): The MCP server.
        client (MuseScoreClient): The client connected to the plugin.
    """

    async def positions(start: Bar, end: Optional[Bar]):
        bars = await bar_numbers(client)
        first, last = bars.bounds(start, end if end is not None else start)
        return bars, first, last

    @mcp.tool(
        description=(
            "Add a slur (phrasing/legato curve, not a tie) from the note at start_measure/start_beat to the note "
            "at end_measure/end_beat, in one staff and voice. E.g. start_measure=12, start_beat=1, end_measure=13, "
            "end_beat=3, staff=0. Remove with remove_marks(kinds=['slurs'])."
        ),
        tags={"notation"},
    )
    async def add_slur(
        start_measure: Annotated[Bar, f"Bar of the first note, {BAR_HELP}"],
        end_measure: Annotated[
            Optional[Bar], "Bar of the last note. Defaults to start_measure."
        ] = None,
        start_beat: Annotated[float, POSITION_BEAT_HELP] = 1,
        end_beat: Annotated[Optional[float], END_NOTE_HELP] = None,
        staff: Annotated[int, STAFF_HELP] = 0,
        voice: Annotated[int, VOICE_HELP] = 0,
    ):
        bars, first, last = await positions(start_measure, end_measure)
        params = {
            "startMeasure": first,
            "endMeasure": last,
            "startBeat": start_beat,
            "staff": staff,
            "voice": voice,
        }
        if end_beat is not None:
            params["endBeat"] = end_beat
        return await send(client, bars, "addSlur", params)

    @mcp.tool(
        description=(
            "Add a crescendo or diminuendo hairpin (soufflet) in one staff, from the note at start_measure/"
            "start_beat to the end of the note at end_measure/end_beat. Remove with remove_marks(kinds=['hairpins'])."
        ),
        tags={"notation"},
    )
    async def add_hairpin(
        start_measure: Annotated[Bar, f"First bar, {BAR_HELP}"],
        end_measure: Annotated[
            Optional[Bar], "Last bar. Defaults to start_measure."
        ] = None,
        type: Annotated[
            Literal["crescendo", "diminuendo"], "Opening (<) or closing (>)"
        ] = "crescendo",
        start_beat: Annotated[float, POSITION_BEAT_HELP] = 1,
        end_beat: Annotated[Optional[float], END_NOTE_HELP] = None,
        staff: Annotated[int, STAFF_HELP] = 0,
    ):
        bars, first, last = await positions(start_measure, end_measure)
        params = {
            "startMeasure": first,
            "endMeasure": last,
            "startBeat": start_beat,
            "staff": staff,
            "type": type,
        }
        if end_beat is not None:
            params["endBeat"] = end_beat
        return await send(client, bars, "addHairpin", params)

    @mcp.tool(
        description=(
            "Add a fermata (point d'orgue) on the note or rest at a bar and beat, in every staff from first_staff "
            "to last_staff (all staves by default, as a choir fermata usually is). A fermata already there is "
            "replaced. Remove with remove_marks(kinds=['fermatas'])."
        ),
        tags={"notation"},
    )
    async def add_fermata(
        measure: Annotated[Bar, f"Bar, {BAR_HELP}"],
        beat: Annotated[float, POSITION_BEAT_HELP] = 1,
        kind: Annotated[
            Literal["normal", "short", "long", "very_long"], "Fermata shape"
        ] = "normal",
        first_staff: Annotated[int, "First staff (0-based)"] = 0,
        last_staff: Annotated[
            Optional[int],
            "Last staff (0-based, inclusive). Defaults to the last staff.",
        ] = None,
        voice: Annotated[int, VOICE_HELP] = 0,
    ):
        bars, first, _ = await positions(measure, None)
        params = {
            "measure": first,
            "beat": beat,
            "kind": kind,
            "voice": voice,
            "startStaff": first_staff,
        }
        if last_staff is not None:
            params["endStaff"] = last_staff + 1
        return await send(client, bars, "addFermata", params)

    @mcp.tool(
        description=(
            "Add a dynamic (nuance: ppp, pp, p, mp, mf, f, ff, fff, fp, sf, sfz) under the note or rest at a bar "
            "and beat, in each staff from first_staff to last_staff (one staff by default). It also sets the "
            "playback volume. A dynamic already there is replaced. Remove with remove_marks(kinds=['dynamics'])."
        ),
        tags={"notation"},
    )
    async def add_dynamic(
        measure: Annotated[Bar, f"Bar, {BAR_HELP}"],
        dynamic: Annotated[
            Literal[
                "ppp",
                "pp",
                "p",
                "mp",
                "mf",
                "f",
                "ff",
                "fff",
                "fp",
                "sf",
                "sfz",
            ],
            "The dynamic",
        ],
        beat: Annotated[float, POSITION_BEAT_HELP] = 1,
        first_staff: Annotated[int, "First staff (0-based)"] = 0,
        last_staff: Annotated[
            Optional[int],
            "Last staff (0-based, inclusive). Defaults to first_staff.",
        ] = None,
        voice: Annotated[int, VOICE_HELP] = 0,
    ):
        bars, first, _ = await positions(measure, None)
        params = {
            "measure": first,
            "beat": beat,
            "dynamic": dynamic,
            "voice": voice,
            "startStaff": first_staff,
            "endStaff": (last_staff if last_staff is not None else first_staff)
            + 1,
        }
        return await send(client, bars, "addDynamic", params)

    @mcp.tool(
        description=(
            "Remove slurs, hairpins, fermatas, dynamics and/or lines (trill lines, 8va/8vb, pedal, rit./accel.) that "
            "start in a range of bars (and beats) and staves."
        ),
        tags={"notation"},
    )
    async def remove_marks(
        start_measure: Annotated[Bar, f"First bar, {BAR_HELP}"],
        end_measure: Annotated[
            Optional[Bar], "Last bar (inclusive). Defaults to start_measure."
        ] = None,
        kinds: Annotated[List[Kind], "What to remove"] = [
            "slurs",
            "hairpins",
            "fermatas",
            "dynamics",
            "lines",
        ],
        first_staff: Annotated[int, "First staff (0-based)"] = 0,
        last_staff: Annotated[
            Optional[int],
            "Last staff (0-based, inclusive). Defaults to the last staff.",
        ] = None,
        start_beat: Annotated[
            Optional[float],
            "Beat in start_measure where the range starts. Defaults to its start.",
        ] = None,
        end_beat: Annotated[Optional[float], END_BEAT_HELP] = None,
        voice: Annotated[
            Optional[int],
            "Only slurs of this voice (0-based). Defaults to all voices.",
        ] = None,
    ):
        bars, params = await bar_range(
            client, start_measure, end_measure, first_staff, last_staff
        )
        beat_params(params, start_beat, end_beat)
        params["kinds"] = kinds
        if voice is not None:
            params["voice"] = voice
        return await send(client, bars, "removeMarks", params)


MARKS = Literal[
    "trill",
    "mordent",
    "inverted_mordent",
    "turn",
    "inverted_turn",
    "acciaccatura",
    "appoggiatura",
    "arpeggio",
    "arpeggio_up",
    "arpeggio_down",
    "tremolo_8",
    "tremolo_16",
    "tremolo_32",
    "breath",
    "caesura",
    "a_tempo",
]
LINES = Literal[
    "trill_line",
    "ottava_8va",
    "ottava_8vb",
    "ottava_15ma",
    "ottava_15mb",
    "pedal",
    "rit",
    "accel",
]


def setup_ornament_tools(mcp: FastMCP, client: MuseScoreClient) -> None:
    """Register the ornament/chord-mark and line tools.

    Args:
        mcp (FastMCP): The MCP server.
        client (MuseScoreClient): The client connected to the plugin.
    """

    @mcp.tool(
        description=(
            "Add a mark to the note (or rest, for breath/caesura/a_tempo) at a bar and beat: ornaments 'trill', "
            "'mordent', 'inverted_mordent', 'turn', 'inverted_turn'; grace notes 'acciaccatura', 'appoggiatura' "
            "(at grace_pitch, MIDI, else the main note's pitch); 'arpeggio' (also _up, _down); single-note "
            "tremolo 'tremolo_8', 'tremolo_16', 'tremolo_32'; 'breath' (comma after the note), 'caesura' (//); "
            "'a_tempo' (text above the system). Undo with undo."
        ),
        tags={"notation"},
    )
    async def add_chord_mark(
        measure: Annotated[Bar, f"Bar, {BAR_HELP}"],
        mark: Annotated[MARKS, "The mark"],
        beat: Annotated[float, POSITION_BEAT_HELP] = 1,
        staff: Annotated[int, STAFF_HELP] = 0,
        voice: Annotated[int, VOICE_HELP] = 0,
        grace_pitch: Annotated[
            Optional[int], "MIDI pitch of a grace note (e.g. 74 = D5)"
        ] = None,
    ):
        bars = await bar_numbers(client)
        params = {
            "measure": bars.position(measure),
            "beat": beat,
            "mark": mark,
            "staff": staff,
            "voice": voice,
        }
        if grace_pitch is not None:
            params["gracePitch"] = grace_pitch
        return await send(client, bars, "addChordMark", params)

    @mcp.tool(
        description=(
            "Add a line over a range of one staff, from the note at start_measure/start_beat to the end of the "
            "note at end_measure/end_beat: 'trill_line' (tr~~~), 'ottava_8va', 'ottava_8vb', 'ottava_15ma', "
            "'ottava_15mb', 'pedal' (piano pedal), 'rit' or 'accel' (rit./accel. with a dashed line, which also "
            "changes the playback tempo). Remove with remove_marks(kinds=['lines'])."
        ),
        tags={"notation"},
    )
    async def add_line(
        start_measure: Annotated[Bar, f"First bar, {BAR_HELP}"],
        line: Annotated[LINES, "The line"],
        end_measure: Annotated[
            Optional[Bar], "Last bar. Defaults to start_measure."
        ] = None,
        start_beat: Annotated[float, POSITION_BEAT_HELP] = 1,
        end_beat: Annotated[Optional[float], END_NOTE_HELP] = None,
        staff: Annotated[int, STAFF_HELP] = 0,
    ):
        bars = await bar_numbers(client)
        first, last = bars.bounds(
            start_measure,
            end_measure if end_measure is not None else start_measure,
        )
        params = {
            "startMeasure": first,
            "endMeasure": last,
            "startBeat": start_beat,
            "line": line,
            "staff": staff,
        }
        if end_beat is not None:
            params["endBeat"] = end_beat
        return await send(client, bars, "addLine", params)
