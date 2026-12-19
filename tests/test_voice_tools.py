"""Exercise public MCP schemas and protocol without touching a real score."""

import asyncio

import pytest
from fastmcp import Client

import server
from src.client import MuseScoreClient


class Plugin(MuseScoreClient):
    def __init__(self):
        self.calls = []

    async def send_command(self, action, params=None):
        self.calls.append((action, params))
        return {
            "success": True,
            "result": {"voice": (params or {}).get("voice")},
        }


def invoke(name, arguments):
    plugin = Plugin()

    async def call():
        async with Client(server.create_server(plugin)) as client:
            return await client.call_tool(name, arguments, raise_on_error=False)

    return plugin, asyncio.run(call())


@pytest.mark.parametrize(
    "name,arguments,action,params",
    [
        (
            "get_voice_content",
            {"staff": 1, "voice": 4},
            "getVoiceContent",
            {"staff": 1, "voice": 4, "firstMeasure": 1},
        ),
        (
            "get_voice_content",
            {"staff": 0, "voice": 2, "first_measure": 3, "last_measure": 5},
            "getVoiceContent",
            {"staff": 0, "voice": 2, "firstMeasure": 3, "lastMeasure": 5},
        ),
        (
            "create_voice",
            {"staff": 1, "voice": 4},
            "createVoice",
            {"staff": 1, "voice": 4, "firstMeasure": 1},
        ),
        (
            "create_voice",
            {"staff": 0, "voice": 2, "first_measure": 3, "last_measure": 5},
            "createVoice",
            {"staff": 0, "voice": 2, "firstMeasure": 3, "lastMeasure": 5},
        ),
        (
            "clear_voice",
            {"staff": 0, "voice": 1},
            "clearVoice",
            {"staff": 0, "voice": 1, "firstMeasure": 1},
        ),
        (
            "clear_voice",
            {"staff": 1, "voice": 4, "first_measure": 2, "last_measure": 2},
            "clearVoice",
            {"staff": 1, "voice": 4, "firstMeasure": 2, "lastMeasure": 2},
        ),
        (
            "add_voice_note",
            {"staff": 0, "voice": 4, "measure": 2, "pitch": 60},
            "addVoiceNote",
            {
                "staff": 0,
                "voice": 4,
                "measure": 2,
                "pitch": 60,
                "offsetTicks": 0,
                "duration": {"numerator": 1, "denominator": 4},
                "addToChord": False,
            },
        ),
        (
            "add_voice_note",
            {
                "staff": 1,
                "voice": 3,
                "measure": 1,
                "pitch": 0,
                "offset_ticks": 720,
                "duration": {"numerator": 3, "denominator": 8},
                "add_to_chord": True,
            },
            "addVoiceNote",
            {
                "staff": 1,
                "voice": 3,
                "measure": 1,
                "pitch": 0,
                "offsetTicks": 720,
                "duration": {"numerator": 3, "denominator": 8},
                "addToChord": True,
            },
        ),
        (
            "add_voice_rest",
            {"staff": 0, "voice": 2, "measure": 1},
            "addVoiceRest",
            {
                "staff": 0,
                "voice": 2,
                "measure": 1,
                "offsetTicks": 0,
                "duration": {"numerator": 1, "denominator": 4},
            },
        ),
        (
            "add_voice_rest",
            {
                "staff": 1,
                "voice": 4,
                "measure": 2,
                "offset_ticks": 480,
                "duration": {"numerator": 1, "denominator": 128},
            },
            "addVoiceRest",
            {
                "staff": 1,
                "voice": 4,
                "measure": 2,
                "offsetTicks": 480,
                "duration": {"numerator": 1, "denominator": 128},
            },
        ),
        (
            "add_voice_tie",
            {"staff": 0, "voice": 2, "measure": 5},
            "addVoiceTie",
            {"staff": 0, "voice": 2, "measure": 5, "offsetTicks": 0},
        ),
        (
            "add_voice_tie",
            {
                "staff": 1,
                "voice": 1,
                "measure": 15,
                "offset_ticks": 960,
                "pitches": [48, 55],
            },
            "addVoiceTie",
            {
                "staff": 1,
                "voice": 1,
                "measure": 15,
                "offsetTicks": 960,
                "pitches": [48, 55],
            },
        ),
        (
            "exchange_voices",
            {"staff": 0, "voice_a": 1, "voice_b": 4},
            "exchangeVoices",
            {"staff": 0, "voiceA": 1, "voiceB": 4, "firstMeasure": 1},
        ),
        (
            "exchange_voices",
            {
                "staff": 1,
                "voice_a": 2,
                "voice_b": 3,
                "first_measure": 2,
                "last_measure": 4,
            },
            "exchangeVoices",
            {
                "staff": 1,
                "voiceA": 2,
                "voiceB": 3,
                "firstMeasure": 2,
                "lastMeasure": 4,
            },
        ),
    ],
)
def test_explicit_voice_and_position_are_forwarded_without_index_conversion(
    name, arguments, action, params
):
    plugin, result = invoke(name, arguments)
    assert not result.is_error
    assert result.data["success"]
    assert plugin.calls == [(action, params)]


@pytest.mark.parametrize(
    "updates",
    [
        {"staff": -1},
        {"staff": True},
        {"staff": 0.0},
        {"staff": "0"},
        {"voice": 0},
        {"voice": 5},
        {"voice": False},
        {"voice": 2.0},
        {"measure": 0},
        {"measure": True},
        {"measure": 1.5},
        {"pitch": -1},
        {"pitch": 128},
        {"pitch": True},
        {"pitch": 60.0},
        {"offset_ticks": -1},
        {"offset_ticks": False},
        {"offset_ticks": 1.5},
        {"add_to_chord": "false"},
        {"add_to_chord": 1},
        {"duration": None},
        {"duration": {}},
        {"duration": {"numerator": 0, "denominator": 4}},
        {"duration": {"numerator": -1, "denominator": 4}},
        {"duration": {"numerator": True, "denominator": 4}},
        {"duration": {"numerator": 1.0, "denominator": 4}},
        {"duration": {"numerator": 1, "denominator": 0}},
        {"duration": {"numerator": 1, "denominator": False}},
        {"duration": {"numerator": 1, "denominator": 3}},
        {"duration": {"numerator": 1, "denominator": 256}},
        {"duration": {"numerator": 5, "denominator": 1}},
        {"duration": {"numerator": 1, "denominator": "4"}},
        {"duration": {"numerator": 1, "denominator": 4, "dots": 1}},
    ],
)
def test_invalid_note_cannot_reach_selected_document(updates):
    plugin, result = invoke(
        "add_voice_note",
        {"staff": 0, "voice": 2, "measure": 1, "pitch": 60, **updates},
    )
    assert result.is_error
    assert not plugin.calls


@pytest.mark.parametrize(
    "name,arguments",
    [
        ("get_voice_content", {"staff": 0, "voice": 0}),
        ("get_voice_content", {"staff": 0, "voice": 1, "first_measure": 0}),
        ("get_voice_content", {"staff": 0, "voice": 1, "last_measure": True}),
        (
            "get_voice_content",
            {"staff": 0, "voice": 1, "first_measure": 3, "last_measure": 2},
        ),
        ("exchange_voices", {"staff": 0, "voice_a": 2, "voice_b": 2}),
        ("exchange_voices", {"staff": 0, "voice_a": 1, "voice_b": 5}),
        ("exchange_voices", {"staff": 0, "voice_a": 0, "voice_b": 4}),
        ("exchange_voices", {"staff": -1, "voice_a": 1, "voice_b": 4}),
        ("exchange_voices", {"staff": 0, "voice_a": True, "voice_b": 4}),
        (
            "exchange_voices",
            {
                "staff": 0,
                "voice_a": 1,
                "voice_b": 4,
                "first_measure": 5,
                "last_measure": 4,
            },
        ),
        ("add_voice_rest", {"staff": 0, "voice": 5, "measure": 1}),
        ("add_voice_tie", {"staff": -1, "voice": 1, "measure": 1}),
        ("add_voice_tie", {"staff": 0, "voice": 0, "measure": 1}),
        ("add_voice_tie", {"staff": 0, "voice": 5, "measure": 1}),
        ("add_voice_tie", {"staff": 0, "voice": 1, "measure": 0}),
        (
            "add_voice_tie",
            {"staff": 0, "voice": 1, "measure": 1, "offset_ticks": -1},
        ),
        (
            "add_voice_tie",
            {"staff": 0, "voice": 1, "measure": 1, "pitches": []},
        ),
        (
            "add_voice_tie",
            {"staff": 0, "voice": 1, "measure": 1, "pitches": [60, 128]},
        ),
        (
            "add_voice_tie",
            {"staff": 0, "voice": 1, "measure": 1, "pitches": [True]},
        ),
        ("add_voice_rest", {"staff": 0, "voice": 2, "measure": 0}),
        (
            "add_voice_rest",
            {"staff": 0, "voice": 2, "measure": 1, "offset_ticks": True},
        ),
        (
            "add_voice_rest",
            {
                "staff": 0,
                "voice": 2,
                "measure": 1,
                "duration": {"numerator": 1, "denominator": 7},
            },
        ),
    ],
)
def test_invalid_reads_rests_and_exchanges_never_send_commands(name, arguments):
    plugin, result = invoke(name, arguments)
    assert result.is_error
    assert not plugin.calls


@pytest.mark.parametrize("name", ["create_voice", "clear_voice"])
@pytest.mark.parametrize(
    "updates",
    [
        {"staff": -1},
        {"staff": True},
        {"staff": "0"},
        {"voice": 0},
        {"voice": 5},
        {"voice": False},
        {"voice": 2.0},
        {"first_measure": 0},
        {"first_measure": True},
        {"last_measure": False},
        {"last_measure": "3"},
        {"first_measure": 3, "last_measure": 2},
    ],
)
def test_invalid_voice_lifecycle_target_cannot_reach_document(name, updates):
    plugin, result = invoke(name, {"staff": 0, "voice": 2, **updates})
    assert result.is_error
    assert not plugin.calls


def test_voice_tools_describe_indices_replacement_and_save_behavior():
    async def discover():
        async with Client(server.mcp) as client:
            return {tool.name: tool for tool in await client.list_tools()}

    tools = asyncio.run(discover())
    voice_names = {
        "get_voice_content",
        "create_voice",
        "clear_voice",
        "add_voice_note",
        "add_voice_rest",
        "add_voice_tie",
        "exchange_voices",
    }
    assert voice_names <= tools.keys()
    for name in voice_names:
        tool = tools[name]
        assert "1–4" in tool.description and "0-based" in tool.description
        assert all(
            prop.get("description")
            for prop in tool.input_schema["properties"].values()
        )
        assert tool.input_schema["properties"]["staff"]["type"] == "integer"
    assert tools["get_voice_content"].annotations.read_only_hint
    for name in {"add_voice_note", "add_voice_rest"}:
        description = tools[name].description
        assert "replaces content" in description
        assert "get_voice_content" in description
        assert "Does not save" in description
        assert "tuplets or tied notes" in description
    tie = tools["add_voice_tie"]
    assert "across a barline" in tie.description
    assert "Does not save" in tie.description
    assert tie.annotations.destructive_hint is False
    for name in {"create_voice", "clear_voice"}:
        description = tools[name].description
        assert "get_voice_content" in description
        assert "Does not save" in description
        assert "whole-measure range" in description
    assert "only in empty measures" in tools["create_voice"].description
    assert (
        "are skipped without modification" in tools["create_voice"].description
    )
    assert "cannot create a fifth voice" in tools["create_voice"].description
    assert tools["create_voice"].annotations.destructive_hint is False
    assert "Voice 1 retains" in tools["clear_voice"].description
    assert "voices 2–4 become inactive" in tools["clear_voice"].description
    assert "Rejects tuplets or tied notes" in tools["clear_voice"].description
    assert tools["clear_voice"].annotations.destructive_hint is True
    assert server.mcp.instructions
    assert "voices 1–4" in server.mcp.instructions
    assert "get_voice_content" in server.mcp.instructions


HALF = {"numerator": 1, "denominator": 2}


def test_write_voice_notes_converts_names_to_pitch_and_spelling():
    plugin, result = invoke(
        "write_voice_notes",
        {
            "staff": 0,
            "voice": 2,
            "events": [
                {
                    "measure": 5,
                    "duration": HALF,
                    "pitches": ["Cb3", "B3", 60],
                },
                {
                    "measure": 5,
                    "offset_ticks": 960,
                    "duration": HALF,
                    "pitches": ["F##4"],
                    "tie": True,
                },
                {"measure": 6, "duration": HALF, "pitches": []},
            ],
        },
    )
    assert not result.is_error
    ((action, params),) = plugin.calls
    assert action == "writeVoiceNotes"
    assert [e["notes"] for e in params["events"]] == [
        [{"pitch": 47, "tpc": 7}, {"pitch": 59, "tpc": 19}, {"pitch": 60}],
        [{"pitch": 67, "tpc": 27}],
        [],
    ]
    assert [e["tie"] for e in params["events"]] == [False, True, False]
    assert [e["offsetTicks"] for e in params["events"]] == [0, 960, 0]


@pytest.mark.parametrize(
    "event",
    [
        {},
        {"measure": 1, "duration": HALF},
        {"measure": 0, "duration": HALF, "pitches": [60]},
        {"measure": 1, "duration": HALF, "pitches": [128]},
        {"measure": 1, "duration": HALF, "pitches": ["H4"]},
        {"measure": 1, "duration": HALF, "pitches": ["C-2"]},
        {"measure": 1, "duration": HALF, "pitches": ["B2", "Cb3"]},
        {"measure": 1, "duration": HALF, "pitches": 60},
        {"measure": 1, "duration": HALF, "pitches": [], "tie": True},
        {"measure": 1, "duration": HALF, "pitches": [60], "tie": 1},
        {"measure": 1, "duration": HALF, "pitches": [60], "offset": 480},
    ],
)
def test_one_invalid_event_stops_the_whole_batch(event):
    good = {"measure": 1, "duration": HALF, "pitches": [60]}
    plugin, result = invoke(
        "write_voice_notes",
        {"staff": 0, "voice": 1, "events": [good, event]},
    )
    assert result.is_error and "events[1]" in result.content[0].text
    assert not plugin.calls


def test_add_voice_note_takes_a_note_name():
    plugin, result = invoke(
        "add_voice_note",
        {"staff": 0, "voice": 1, "measure": 1, "pitch": "Gb4"},
    )
    assert not result.is_error
    assert plugin.calls[0][1]["pitch"] == 66
    assert plugin.calls[0][1]["tpc"] == 8


@pytest.mark.parametrize(
    "reply",
    [
        {"status": "error", "message": "no room", "result": {"error": "x"}},
        {"error": "Select a score"},
    ],
)
def test_a_failed_voice_command_is_a_tool_error(reply):
    class Failing(Plugin):
        async def send_command(self, action, params=None):
            return reply

    async def call():
        async with Client(server.create_server(Failing())) as client:
            return await client.call_tool(
                "add_voice_note",
                {"staff": 0, "voice": 1, "measure": 1, "pitch": 60},
                raise_on_error=False,
            )

    assert asyncio.run(call()).is_error


def test_find_voice_tie_candidates_lists_without_editing():
    def chord(start, ticks, *pitches, tied=()):
        return {
            "name": "Chord",
            "startTick": start,
            "durationTicks": ticks,
            "notes": [
                {"pitchMidi": p, **({"tieForward": True} if p in tied else {})}
                for p in pitches
            ],
        }

    class Reading(Plugin):
        async def send_command(self, action, params=None):
            self.calls.append((action, params))
            bars = [
                [chord(0, 960, 60), chord(960, 960, 60, 64, 67, tied=[64])],
                [chord(1920, 480, 60, 64), chord(2880, 960, 60)],
                [chord(3840, 1920, 60)],
            ]
            return {
                "status": "success",
                "result": {
                    "measures": [
                        {"measure": i + 1, "startTick": 1920 * i, "elements": b}
                        for i, b in enumerate(bars)
                    ]
                },
            }

    def find(**arguments):
        plugin = Reading()

        async def call():
            async with Client(server.create_server(plugin)) as client:
                return await client.call_tool(
                    "find_voice_tie_candidates",
                    {"staff": 0, "voice": 1, **arguments},
                )

        data = asyncio.run(call()).data
        assert [action for action, _ in plugin.calls] == ["getVoiceContent"]
        return [
            (c["measure"], c["offset_ticks"], c["pitches"])
            for c in data["candidates"]
        ]

    assert find() == [(1, 960, [60]), (2, 960, [60])]
    assert find(last_measure=1) == [(1, 960, [60])]
    assert find(barlines_only=False) == [
        (1, 0, [60]),
        (1, 960, [60]),
        (2, 960, [60]),
    ]


def test_set_score_title_sends_only_the_given_fields():
    plugin, result = invoke("set_score_title", {"title": "T", "composer": ""})
    assert not result.is_error
    assert plugin.calls == [("setScoreTitle", {"title": "T", "composer": ""})]
