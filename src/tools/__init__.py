"""MCP tools for MuseScore operations."""

from .arranging import setup_arranging_tools
from .connection import setup_connection_tools
from .expression import setup_expression_tools, setup_ornament_tools
from .files import setup_file_tools
from .formatting import setup_formatting_tools
from .let_ring_tools import setup_let_ring_tools
from .navigation import setup_navigation_tools
from .notes_measures import setup_notes_measures_tools
from .pedal_tools import setup_pedal_tools
from .relocation_tools import setup_relocation_tools
from .render import setup_render_tools
from .score_file import setup_score_file_tools
from .score_title import setup_score_title_tools
from .sequences import setup_sequence_tools
from .staff_instruments import setup_staff_instruments_tools
from .staff_text_tools import setup_staff_text_tools
from .structure import setup_structure_tools
from .style import setup_style_tools
from .tablature_tools import setup_tablature_tools
from .time_tempo import setup_time_tempo_tools
from .voices import setup_voice_tools
from .voices_revision import setup_notation_revision_tools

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
    "setup_score_title_tools",
    "setup_style_tools",
    "setup_render_tools",
    "setup_file_tools",
    "setup_voice_tools",
    "setup_notation_revision_tools",
    "setup_pedal_tools",
    "setup_let_ring_tools",
    "setup_staff_text_tools",
    "setup_tablature_tools",
    "setup_relocation_tools",
]
