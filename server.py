"""The MCP server, which connects the MCP tools to the MuseScore plugin."""

import logging
import sys

from fastmcp import FastMCP

# Import modular components
from src.client import MuseScoreClient
from src.tools import (
    setup_arranging_tools,
    setup_connection_tools,
    setup_expression_tools,
    setup_formatting_tools,
    setup_navigation_tools,
    setup_ornament_tools,
    setup_notes_measures_tools,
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

# Create the MCP app and client
mcp = FastMCP("MuseScore Assistant")
client = MuseScoreClient()

# Setup all tool categories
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

# Main entry point
if __name__ == "__main__":
    mcp.run()
