"""Copying, transposing, checking bars, vertical spacing and exporting."""

import os
from pathlib import Path
from typing import Annotated, Any, Dict, Optional

from fastmcp import FastMCP
from fastmcp.exceptions import ToolError

from ..bars import BAR_HELP, Bar, bar_numbers, send
from ..client import MuseScoreClient
from ..client.multi_client import MultiMuseScoreClient
from ..files.saving import EXPORT_FORMATS as STAGED_FORMATS
from ..files.saving import ScoreFiles
from .formatting import END_BEAT_HELP, bar_range, beat_params

EXPORT_FORMATS = {
    "pdf",
    "mp3",
    "wav",
    "ogg",
    "flac",
    "mid",
    "midi",
    "mxl",
    "musicxml",
    "xml",
    "png",
    "svg",
}

# Friendly names of the vertical spacing settings, and MuseScore's style keys
SPACING_KEYS = {
    "staff_distance": "staffDistance",
    "grand_staff_distance": "akkoladeDistance",
    "min_system_distance": "minSystemDistance",
    "max_system_distance": "maxSystemDistance",
    "vertical_justification": "enableVerticalSpread",
    "max_staff_spread": "maxStaffSpread",
    "max_system_spread": "maxSystemSpread",
}


def export_roots() -> list[Path]:
    """Folders exports may go into.

    MUSESCORE_EXPORT_DIRS (separated by os.pathsep), else the music folders.
    """
    env = os.environ.get("MUSESCORE_EXPORT_DIRS")
    names = (
        env.split(os.pathsep)
        if env
        else ["~/Music", "~/Musique", "~/Documents/MuseScore4"]
    )
    return [Path(n).expanduser().resolve() for n in names if n]


def setup_arranging_tools(mcp: FastMCP, client: MuseScoreClient) -> None:
    """Register the copy, transpose, bar check, spacing and export tools.

    Args:
        mcp (FastMCP): The MCP server.
        client (MuseScoreClient): The client connected to the plugin.
    """

    @mcp.tool(
        description=(
            "Transpose the notes of a range of bars (and beats) and staves by a number of semitones (12 = an "
            "octave up, -12 down), as the arrow keys do; MuseScore picks the spelling. Each semitone is one undo step."
        ),
        tags={"notation"},
    )
    async def transpose(
        semitones: Annotated[int, "Semitones, positive up, negative down"],
        start_measure: Annotated[Bar, f"First bar, {BAR_HELP}"],
        end_measure: Annotated[
            Optional[Bar], "Last bar (inclusive). Defaults to start_measure."
        ] = None,
        first_staff: Annotated[int, "First staff (0-based)"] = 0,
        last_staff: Annotated[
            Optional[int],
            "Last staff (0-based, inclusive). Defaults to the last staff.",
        ] = None,
        start_beat: Annotated[
            Optional[float],
            "Beat in start_measure where it starts. Defaults to its start.",
        ] = None,
        end_beat: Annotated[Optional[float], END_BEAT_HELP] = None,
    ):
        bars, params = await bar_range(
            client, start_measure, end_measure, first_staff, last_staff
        )
        beat_params(params, start_beat, end_beat)
        params["semitones"] = semitones
        return await send(client, bars, "transposeRange", params)

    @mcp.tool(
        description=(
            "Copy the notes and rests of one staff and voice over a range of bars to another staff and/or voice "
            "(e.g. soprano voice 1 to tenor), at the same bars or from to_measure/to_beat, optionally transposed. "
            "The target's music there is overwritten. Pitches, durations and ties are copied; tuplets are refused; "
            "lyrics and markings are not copied. A target voice 2-4 must already have rests where notes go."
        ),
        tags={"notation"},
    )
    async def copy_passage(
        start_measure: Annotated[Bar, f"First bar, {BAR_HELP}"],
        to_staff: Annotated[int, "Target staff (0-based)"],
        end_measure: Annotated[
            Optional[Bar], "Last bar (inclusive). Defaults to start_measure."
        ] = None,
        from_staff: Annotated[int, "Source staff (0-based)"] = 0,
        from_voice: Annotated[int, "Source voice (0-based)"] = 0,
        to_voice: Annotated[
            Optional[int], "Target voice (0-based). Defaults to from_voice."
        ] = None,
        to_measure: Annotated[
            Optional[Bar], "Bar to copy to. Defaults to the same bars."
        ] = None,
        to_beat: Annotated[float, "Beat in to_measure to copy to"] = 1,
        start_beat: Annotated[
            Optional[float],
            "Beat in start_measure where it starts. Defaults to its start.",
        ] = None,
        end_beat: Annotated[Optional[float], END_BEAT_HELP] = None,
        semitones: Annotated[
            int, "Transposition of the copy, in semitones"
        ] = 0,
    ):
        bars = await bar_numbers(client)
        first, last = bars.bounds(
            start_measure,
            end_measure if end_measure is not None else start_measure,
        )
        params: Dict[str, Any] = {
            "startMeasure": first,
            "endMeasure": last,
            "fromStaff": from_staff,
            "fromVoice": from_voice,
            "toStaff": to_staff,
            "toVoice": to_voice if to_voice is not None else from_voice,
            "semitones": semitones,
        }
        beat_params(params, start_beat, end_beat)
        if to_measure is not None:
            params["toMeasure"] = bars.position(to_measure)
            params["toBeat"] = to_beat
        return await send(client, bars, "copyPassage", params)

    @mcp.tool(
        description=(
            "Check that bars are complete: for each bar, staff and voice, the written length against the bar's "
            "length. Lists bars whose voice 1 is incomplete, and any voice that is too long (ticks: 480 = a quarter). "
            "Also lists bars whose length differs from their time signature (pickups, edited bars)."
        ),
        tags={"inspection"},
    )
    async def check_measures(
        start_measure: Annotated[
            Optional[Bar], f"First bar, {BAR_HELP}. Defaults to the first."
        ] = None,
        end_measure: Annotated[
            Optional[Bar], "Last bar. Defaults to the last."
        ] = None,
        first_staff: Annotated[int, "First staff (0-based)"] = 0,
        last_staff: Annotated[
            Optional[int],
            "Last staff (0-based, inclusive). Defaults to the last staff.",
        ] = None,
    ):
        bars, params = await bar_range(
            client,
            start_measure,
            end_measure,
            first_staff,
            last_staff,
            to_end=True,
        )
        return await send(client, bars, "checkMeasures", params)

    @mcp.tool(
        description=(
            "Change the vertical spacing (Format → Style → Page), in staff spaces: staff_distance (between staves "
            "of a system, MuseScore default 6.5), grand_staff_distance (inside a piano brace, 6.5), "
            "min_system_distance / max_system_distance (between systems, 8.5 / 15), vertical_justification "
            "(spread staves and systems to fill the page), max_staff_spread / max_system_spread (how far that may "
            "spread them). Staves too far apart: lower staff_distance and max_staff_spread, or turn "
            "vertical_justification off. Only the values given change; the reply gives all of them afterwards."
        ),
        tags={"layout"},
    )
    async def set_spacing(
        staff_distance: Annotated[
            Optional[float], "staff distance (unchanged if omitted)"
        ] = None,
        grand_staff_distance: Annotated[
            Optional[float], "grand staff distance (unchanged if omitted)"
        ] = None,
        min_system_distance: Annotated[
            Optional[float], "min system distance (unchanged if omitted)"
        ] = None,
        max_system_distance: Annotated[
            Optional[float], "max system distance (unchanged if omitted)"
        ] = None,
        vertical_justification: Annotated[
            Optional[bool], "vertical justification (unchanged if omitted)"
        ] = None,
        max_staff_spread: Annotated[
            Optional[float], "max staff spread (unchanged if omitted)"
        ] = None,
        max_system_spread: Annotated[
            Optional[float], "max system spread (unchanged if omitted)"
        ] = None,
    ):
        given = {
            "staff_distance": staff_distance,
            "grand_staff_distance": grand_staff_distance,
            "min_system_distance": min_system_distance,
            "max_system_distance": max_system_distance,
            "vertical_justification": vertical_justification,
            "max_staff_spread": max_staff_spread,
            "max_system_spread": max_system_spread,
        }
        for name, value in given.items():
            if value is not None:
                await client.request(
                    "setStyle", {"key": SPACING_KEYS[name], "value": value}
                )
        result = await client.request(
            "getStyle", {"keys": list(SPACING_KEYS.values())}
        )
        styles = result["styles"]
        return {name: styles.get(key) for name, key in SPACING_KEYS.items()}

    @mcp.tool(
        description=(
            "Export the score open in MuseScore to a file: PDF, MP3, WAV, OGG, FLAC, MIDI (.mid), MusicXML (.mxl, "
            ".musicxml), PNG or SVG, chosen by the path's extension. Give an absolute path; an existing file is "
            "refused unless overwrite=true. Only folders under the music folders (or MUSESCORE_EXPORT_DIRS) are allowed. The open score itself is not saved or changed."
        ),
        tags={"file"},
    )
    async def export_score(
        path: Annotated[
            str, "Absolute path of the file to write, e.g. /home/me/Kyrie.pdf"
        ],
        overwrite: Annotated[bool, "Replace a file already there"] = False,
        instance_id: Annotated[
            Optional[str],
            "Export this instance without changing the selected editing target",
        ] = None,
    ):
        target = Path(path).expanduser()
        if not target.is_absolute():
            raise ToolError("Give an absolute path")
        ext = target.suffix.lower().lstrip(".")
        if ext not in EXPORT_FORMATS:
            raise ToolError(
                f"Unknown export format .{ext}; use one of {sorted(EXPORT_FORMATS)}"
            )
        if target.is_symlink():
            raise ToolError(
                f"{target} is a symbolic link; refusing to write through it"
            )
        target = target.resolve()
        roots = export_roots()
        if not any(target.is_relative_to(r) for r in roots):
            raise ToolError(
                f"Exports may only go inside {', '.join(map(str, roots))} (set MUSESCORE_EXPORT_DIRS to change this)"
            )
        pages = (
            [
                p
                for p in target.parent.iterdir()
                if p.name.startswith(target.stem + "-")
                and p.name.lower().endswith(target.suffix.lower())
            ]
            if ext in {"png", "svg"}
            else []
        )
        if any(p.is_symlink() for p in pages):
            raise ToolError(
                "A page file there is a symbolic link; refusing to write through it"
            )
        if pages and not overwrite:
            raise ToolError(
                f"Page files {target.stem}-*{target.suffix} already exist; pass overwrite=true to replace them"
            )
        if target.exists() and not overwrite:
            raise ToolError(
                f"{target} already exists; pass overwrite=true to replace it"
            )
        if not target.parent.is_dir():
            raise ToolError(f"The folder {target.parent} does not exist")
        # Keep the upstream destination checks for every format. The broker
        # can additionally verify document identity and stage single-file exports.
        if isinstance(client, MultiMuseScoreClient):
            source = (
                client
                if instance_id is None
                else await client.for_instance(instance_id)
            )
            if target.suffix.lower() in STAGED_FORMATS:
                result = await ScoreFiles(source).export_score(
                    str(target), overwrite=overwrite
                )
                if "error" in result:
                    raise ToolError(result["error"])
                return {**result, "files": [str(target)]}
        else:
            if instance_id is not None:
                raise ToolError(
                    "This transport does not support instance selection"
                )
            source = client
        result = await source.request("exportScore", {"path": str(target)})
        # PNG and SVG are written one file per page (name-1.png, ...)
        written = sorted(
            str(p)
            for p in target.parent.iterdir()
            if p.name.startswith(target.stem)
            and p.name.lower().endswith(target.suffix.lower())
        )
        return {
            **result,
            "files": written if ext in {"png", "svg"} else [str(target)],
        }
