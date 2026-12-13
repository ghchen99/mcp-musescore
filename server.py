"""The MCP server, which connects the MCP tools to the MuseScore plugin."""

import logging
import sys

from fastmcp import FastMCP

# Import modular components
from src.client.multi_client import MultiMuseScoreClient
from src.tools import (
    setup_arranging_tools,
    setup_connection_tools,
    setup_expression_tools,
    setup_file_tools,
    setup_formatting_tools,
    setup_navigation_tools,
    setup_notes_measures_tools,
    setup_ornament_tools,
    setup_render_tools,
    setup_score_file_tools,
    setup_sequence_tools,
    setup_staff_instruments_tools,
    setup_structure_tools,
    setup_style_tools,
    setup_time_tempo_tools,
)

# Set up logging
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(name)s - %(levelname)s - %(message)s",
    handlers=[logging.StreamHandler(sys.stderr)],
)
logger = logging.getLogger("MuseScoreMCP")


def create_server(client) -> FastMCP:
    """Register the tool catalog for a broker or a standalone test client."""
    mcp = FastMCP(
        "MuseScore Assistant",
        instructions=(
            "Call list_musescore_instances to identify open scores, then select_musescore_instance "
            "before editing. Selection uses an instance ID, not the foreground window. "
            "If a target disconnects or changes documents, select it again. Do not retry an edit "
            "with an unknown outcome without first checking the score. "
            "Click Start Bridge in the MCP tab of each new window. Use create_score/open_score for new windows, save_score for existing native files, "
            "and save_score_copy/export_score for copies. Creating/opening a file does not change the selected target. "
            "A saved copy does not change the open document path or clear its unsaved state. "
        ),
    )
    setup_connection_tools(mcp, client)
    setup_navigation_tools(mcp, client)
    setup_notes_measures_tools(mcp, client)
    setup_staff_instruments_tools(mcp, client)
    setup_time_tempo_tools(mcp, client)
    setup_sequence_tools(mcp, client)
    setup_structure_tools(mcp, client)
    setup_formatting_tools(mcp, client)
    setup_expression_tools(mcp, client)
    setup_arranging_tools(mcp, client)
    setup_ornament_tools(mcp, client)
    setup_score_file_tools(mcp, client)
    setup_style_tools(mcp, client)
    setup_render_tools(mcp, client)
    setup_file_tools(mcp, client)
    return mcp


client = MultiMuseScoreClient()
mcp = create_server(client)

# Main entry point
if __name__ == "__main__":
    mcp.run(show_banner=False)
