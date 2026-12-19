"""The MCP server, which connects the MCP tools to the MuseScore plugin."""

import logging
import sys

from fastmcp import FastMCP

from src.client import MuseScoreClient

# Import modular components
from src.client.multi_client import MultiMuseScoreClient
from src.tools import (
    setup_arranging_tools,
    setup_connection_tools,
    setup_expression_tools,
    setup_file_tools,
    setup_formatting_tools,
    setup_let_ring_tools,
    setup_navigation_tools,
    setup_notation_revision_tools,
    setup_notes_measures_tools,
    setup_ornament_tools,
    setup_pedal_tools,
    setup_relocation_tools,
    setup_render_tools,
    setup_score_file_tools,
    setup_score_title_tools,
    setup_sequence_tools,
    setup_staff_instruments_tools,
    setup_staff_text_tools,
    setup_structure_tools,
    setup_style_tools,
    setup_tablature_tools,
    setup_time_tempo_tools,
    setup_voice_tools,
)

# Set up logging
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s - %(name)s - %(levelname)s - %(message)s",
    handlers=[logging.StreamHandler(sys.stderr)],
)
logger = logging.getLogger("MuseScoreMCP")


def create_server(client: MuseScoreClient) -> FastMCP:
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
            "For overlapping polyphonic parts within one staff, use get_voice_content before "
            "create_voice, clear_voice, clear_voice_range, write_voice_notes (whole bars in one call), add_voice_note/add_voice_rest, add_voice_tie or exchange_voices. These tools use voices 1–4, "
            "staff indices starting at 0, and measure numbers starting at 1. "
            "There are four fixed voice slots per staff; create activates an empty slot, clear removes its contents. "
            "Voice writes replace content in that voice at the explicit position and do not save. "
            "Notation revision tools use ZERO-BASED voices 0–3 and staff indices. Read notation events "
            "before applying a complete plan; preserve the returned score identity and fingerprint. "
            "These tools merge or move tied notes natively, validate sound conservation, and do not save. "
            "Optional releaseEdits explicitly authorize individual old-to-new note-end corrections only. "
            "apply_pedal_plan adds explicit native sustain-pedal intervals without changing notes."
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
    setup_score_title_tools(mcp, client)
    setup_style_tools(mcp, client)
    setup_render_tools(mcp, client)
    setup_file_tools(mcp, client)
    setup_voice_tools(mcp, client)
    setup_notation_revision_tools(mcp, client)
    setup_pedal_tools(mcp, client)
    setup_let_ring_tools(mcp, client)
    setup_staff_text_tools(mcp, client)
    setup_tablature_tools(mcp, client)
    setup_relocation_tools(mcp, client)
    return mcp


client = MultiMuseScoreClient()
mcp = create_server(client)

# Main entry point
if __name__ == "__main__":
    mcp.run(show_banner=False)
