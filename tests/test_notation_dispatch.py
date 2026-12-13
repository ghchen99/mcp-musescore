"""Check notation commands and validation at the MCP boundary."""

import asyncio
from copy import deepcopy

import pytest
from fastmcp import Client, FastMCP

from src.tools import (
    setup_let_ring_tools,
    setup_pedal_tools,
    setup_relocation_tools,
    setup_staff_text_tools,
    setup_tablature_tools,
)


class RecordingClient:
    selected_instance = "test-window"
    selected_score = "score-a"

    def __init__(self):
        self.calls = []

    async def send_command(self, action, params):
        self.calls.append((action, params))
        return {"success": True}


@pytest.fixture
def dispatch():
    server = FastMCP("notation-contract")
    broker = RecordingClient()
    setup_let_ring_tools(server, broker)
    setup_pedal_tools(server, broker)
    setup_relocation_tools(server, broker)
    setup_staff_text_tools(server, broker)
    setup_tablature_tools(server, broker)

    def call(tool, arguments, *, reject=False):
        async def run():
            async with Client(server) as client:
                return await client.call_tool(
                    tool, arguments, raise_on_error=False
                )

        original = deepcopy(arguments)
        broker.calls.clear()
        result = asyncio.run(run())
        assert arguments == original
        assert result.is_error == reject, result
        if reject:
            assert not broker.calls
            return None
        assert len(broker.calls) == 1
        action, params = broker.calls[0]
        assert action == tool
        return params

    return call


@pytest.fixture
def expected():
    return {"scoreId": "score-a", "nstaves": 2, "nmeasures": 1}


@pytest.mark.parametrize("tool", ["apply_pedal_plan", "apply_let_ring_plan"])
def test_adjacent_spans_sort_and_preserve_hidden_markings(
    dispatch, expected, tool
):
    first = {"staff": 0, "startTick": 0, "endTick": 480, "visible": False}
    second = {"staff": 0, "startTick": 480, "endTick": 960}
    plan = {"expected": expected, "spans": [second, first]}
    assert dispatch(tool, {"plan": plan}) == {**plan, "spans": [first, second]}
    expected["scoreId"] = "other-score"
    dispatch(tool, {"plan": plan}, reject=True)


@pytest.mark.parametrize(
    "change",
    [
        {},
        {"startTick": 240},
        {"endTick": 240, "startTick": 240},
        {"visible": 1, "staff": 1},
        {"staff": 2},
    ],
)
def test_reject_duplicate_overlapping_or_invalid_spans(
    dispatch, expected, change
):
    span = {"staff": 0, "startTick": 0, "endTick": 480}
    plan = {"expected": expected, "spans": [span, {**span, **change}]}
    dispatch("apply_pedal_plan", {"plan": plan}, reject=True)


def test_unicode_staff_text_preserves_staff_and_tick(dispatch, expected):
    a = {"staff": 0, "startTick": 480, "text": "渐弱"}
    b = {"staff": 1, "startTick": 0, "text": "poco rit."}
    plan = {"expected": expected, "texts": [b, a]}
    assert dispatch("apply_staff_text_plan", {"plan": plan}) == {
        **plan,
        "texts": [a, b],
    }
    plan["texts"] = [a, a]
    dispatch("apply_staff_text_plan", {"plan": plan}, reject=True)


@pytest.mark.parametrize(
    "text", [" ", " trailing ", "<b>rit.</b>", "\x7f", "x" * 257]
)
def test_reject_invalid_staff_text(dispatch, expected, text):
    plan = {
        "expected": expected,
        "texts": [{"staff": 0, "startTick": 0, "text": text}],
    }
    dispatch("apply_staff_text_plan", {"plan": plan}, reject=True)


@pytest.fixture
def tab_plan(expected):
    tuning = [40, 45, 50, 55, 59, 64]
    return {
        "expected": {
            **expected,
            "sourceFingerprint": "source-a",
            "endTick": 1920,
        },
        "staves": [
            {
                "staff": 0,
                "staffTypeId": 6,
                "expectedInstrumentId": "guitar-nylon",
                "expectedTransposeChromatic": 0,
                "expectedRawTuning": tuning,
                "expectedEffectiveTuning": tuning.copy(),
            }
        ],
        "notes": [
            {
                "staff": 0,
                "voice": 0,
                "tick": 0,
                "pitch": 64,
                "string": 0,
                "fret": 0,
            }
        ],
    }


def test_tab_read_normalizes_staff_filter(dispatch):
    assert dispatch("read_tablature_state", {}) == {}
    assert dispatch("read_tablature_state", {"staves": [1, 0]}) == {
        "staves": [0, 1]
    }
    dispatch("read_tablature_state", {"staves": [0, 0]}, reject=True)


def test_tab_fingering_preserves_score_identity_and_tuning(dispatch, tab_plan):
    assert dispatch("apply_tablature_plan", {"plan": tab_plan}) == tab_plan
    tab_plan["expected"]["scoreId"] = "score-b"
    dispatch("apply_tablature_plan", {"plan": tab_plan}, reject=True)


@pytest.mark.parametrize(
    "section,change",
    [
        ("staves", None),
        ("notes", None),
        ("staves", {"staffTypeId": 5}),
        ("staves", {"expectedRawTuning": [40]}),
        ("staves", {"replaceInstrumentId": "violin"}),
        ("notes", {"staff": 1}),
        ("notes", {"string": 6}),
        ("notes", {"fret": 25}),
        ("notes", {"tick": 1920}),
    ],
)
def test_reject_invalid_tab_targets(dispatch, tab_plan, section, change):
    items = tab_plan[section]
    if change is None:
        items.append(items[0].copy())
    else:
        items[0].update(change)
    dispatch("apply_tablature_plan", {"plan": tab_plan}, reject=True)


def test_relocation_requires_complete_integer_moves(dispatch, tab_plan):
    move = {
        "fromStaff": 0,
        "toStaff": 1,
        "voice": 0,
        "startTick": 0,
        "endTick": 480,
        "pitch": 64,
    }
    plan = {"expected": tab_plan["expected"], "moves": [move]}
    name = "apply_attack_relocation_plan"
    assert dispatch(name, {"plan": plan}) == plan
    for moves in ([], [move] * 33, [{"pitch": 64}], [{**move, "voice": True}]):
        dispatch(name, {"plan": {**plan, "moves": moves}}, reject=True)
    dispatch(name, {"plan": {"moves": [move]}}, reject=True)
