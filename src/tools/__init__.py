"""MCP tools for MuseScore operations."""

from .arranging import setup_arranging_tools
from .connection import setup_connection_tools
from .expression import setup_expression_tools, setup_ornament_tools
from .files import setup_file_tools
from .formatting import setup_formatting_tools
from .navigation import setup_navigation_tools
from .notes_measures import setup_notes_measures_tools
from .render import setup_render_tools
from .score_file import setup_score_file_tools
from .sequences import setup_sequence_tools
from .staff_instruments import setup_staff_instruments_tools
from .structure import setup_structure_tools
from .style import setup_style_tools
from .time_tempo import setup_time_tempo_tools
from .voices import setup_voice_tools

__all__ = [
    "setup_connection_tools",
    "setup_navigation_tools",
    "setup_notes_measures_tools",
    "setup_staff_instruments_tools",
    "setup_time_tempo_tools",
    "setup_sequence_tools",
    "setup_structure_tools",
    "setup_formatting_tools",
    "setup_expression_tools",
    "setup_arranging_tools",
    "setup_ornament_tools",
    "setup_score_file_tools",
    "setup_style_tools",
    "setup_render_tools",
    "setup_file_tools",
    "setup_voice_tools",
]
