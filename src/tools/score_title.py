"""Title texts of the open score, changed in place."""

from typing import Annotated, Optional

from fastmcp import FastMCP

from ..client import MuseScoreClient


def setup_score_title_tools(mcp: FastMCP, client: MuseScoreClient) -> None:
    """Register the live title tool.

    Args:
        mcp (FastMCP): The server to register the tool on.
        client (MuseScoreClient): The client the tool sends its command through.
    """

    @mcp.tool(
        description=(
            "Change the title, subtitle, composer and lyricist of the open score in place: in the title frame and "
            "in the score properties. Does not reload the score, so the bridge stays connected; prefer it to "
            "set_score_header, which edits the file. Leave a field out to keep it, pass an empty string to remove "
            "it. undo restores the title frame, but not the score properties. Does not save the file."
        ),
        tags={"formatting"},
    )
    async def set_score_title(
        title: Annotated[Optional[str], "Title"] = None,
        subtitle: Annotated[Optional[str], "Subtitle"] = None,
        composer: Annotated[Optional[str], "Composer, shown top-right"] = None,
        lyricist: Annotated[Optional[str], "Lyricist, shown top-left"] = None,
    ):
        fields = {
            "title": title,
            "subtitle": subtitle,
            "composer": composer,
            "lyricist": lyricist,
        }
        return await client.request(
            "setScoreTitle",
            {name: text for name, text in fields.items() if text is not None},
        )
