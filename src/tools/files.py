"""Create, open, save, and export documents through the local MuseScore bridge."""

from typing import Annotated, Callable, Optional

from fastmcp import FastMCP

from ..client import MuseScoreClient
from ..client.multi_client import MultiMuseScoreClient
from ..files.creation import ScoreLauncher
from ..files.saving import ScoreFiles


def setup_file_tools(mcp: FastMCP, client: MuseScoreClient) -> None:
    # The old direct transport remains available to the upstream regression suite.
    """Register document lifecycle tools for multi-score clients."""
    if not isinstance(client, MultiMuseScoreClient):
        return
    launcher = ScoreLauncher(client)
    files = ScoreFiles(client)

    @mcp.tool(
        description="Read the real local document path, native format flag, and unsaved-change state of a score.",
        tags={"files"},
        annotations={"readOnlyHint": True},
    )
    async def get_score_file_info(
        instance_id: Annotated[
            Optional[str], "Exact instance ID; omit to use selected score"
        ] = None,
    ):
        return await client.send_command("getFileInfo", instance_id=instance_id)

    async def launch(operation: Callable, **kwargs: object):
        try:
            return await operation(**kwargs)
        except (ValueError, OSError, RuntimeError) as exc:
            return {"success": False, "error": str(exc)}

    @mcp.tool(
        description=(
            "Create a new native .mscz score at an optional absolute path (default: local generated-scores folder) and open it. "
            "Returns its path and instance ID when connected; does not change the selected editing target. "
            "Use save_score_copy to put a copy at another path."
        ),
        tags={"files"},
    )
    async def create_score(
        title: Annotated[str, "Score title"] = "Untitled",
        instruments: Annotated[
            Optional[list[str]],
            "Supported instruments: piano, violin, viola, cello, flute",
        ] = None,
        measures: Annotated[int, "Number of empty measures, 1 to 1000"] = 8,
        time_signature: Annotated[str, "Meter such as 4/4 or 6/8"] = "4/4",
        key_signature: Annotated[
            int, "Number of sharps; negative for flats, -7 to 7"
        ] = 0,
        path: Annotated[
            Optional[str],
            "Optional absolute .mscz destination; parent folder must exist and file must not exist",
        ] = None,
    ):
        return await launch(
            launcher.create_score,
            title=title,
            instruments=instruments,
            measures=measures,
            time_signature=time_signature,
            key_signature=key_signature,
            path=path,
        )

    @mcp.tool(
        description=(
            "Open an existing local score by absolute path in MuseScore. Supports mscz, mscx, musicxml, mxl and xml. "
            "Returns a new instance ID when unambiguously connected; preserves the selected editing target. "
            "Opening an already-open file may only focus its window; inspect the returned readiness."
        ),
        tags={"files"},
    )
    async def open_score(
        path: Annotated[str, "Absolute path to an existing score file"],
    ):
        return await launch(launcher.open_score, path=path)

    @mcp.tool(
        description=(
            "Save changes to the current native mscz/mscx file of the selected or explicit MuseScore instance. "
            "Verifies its actual document path and save state. Unsaved/imported/cloud scores require a native save "
            "in MuseScore first; create_score already creates a native file suitable for this tool."
        ),
        tags={"files"},
    )
    async def save_score(
        instance_id: Annotated[
            Optional[str], "Exact instance ID; omit to use selected score"
        ] = None,
    ):
        return await files.save_score(instance_id=instance_id)

    @mcp.tool(
        description=(
            "Copy the selected or explicit score's complete saved .mscz file to an absolute path. "
            "Requires no unsaved modifications: explicitly use save_score first when needed. "
            "Does not change the open document path. Imported/unsaved scores and .mscx folders are unsupported. "
            "Existing files are refused unless overwrite=true. Open the copy separately to continue editing it."
        ),
        tags={"files"},
    )
    async def save_score_copy(
        path: Annotated[
            str, "Absolute .mscz destination; parent folder must exist"
        ],
        overwrite: Annotated[
            bool, "Allow replacing this destination file"
        ] = False,
        instance_id: Annotated[
            Optional[str], "Exact instance ID; omit to use selected score"
        ] = None,
    ):
        return await files.save_score_copy(
            path=path, overwrite=overwrite, instance_id=instance_id
        )
