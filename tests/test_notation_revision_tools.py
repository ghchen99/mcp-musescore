"""Contract tests: malformed plans cannot dispatch mutations to a real score."""

import asyncio
from copy import deepcopy

import pytest
from fastmcp import Client, FastMCP

from src.tools.voices_revision import (
    setup_notation_revision_tools,
    validate_notation_layout,
    validate_notation_plan,
    validate_part_arrangement,
)


class Broker:
    selected_instance: str | None = "test-instance"
    selected_score = "test-score"

    def __init__(self):
        self.calls = []

    async def send_command(self, action, params):
        self.calls.append((action, params))
        return {"success": True, "action": action}


def plan():
    note = {
        "pitch": 60,
        "tpc1": 14,
        "tpc2": 14,
        "userVelocity": 0,
        "veloType": 0,
        "tieForward": True,
    }
    return {
        "sources": [{"staff": 0, "voice": 1}, {"staff": 0, "voice": 0}],
        "targets": [
            {
                "staff": 0,
                "voice": 0,
                "events": [
                    {"tick": 0, "durationTicks": 480, "notes": [note]},
                    {
                        "tick": 480,
                        "durationTicks": 480,
                        "notes": [
                            {**note, "tieForward": False, "userVelocity": 12}
                        ],
                    },
                    {"tick": 960, "durationTicks": 960, "notes": []},
                ],
            }
        ],
        "expected": {
            "scoreId": "test-score",
            "nstaves": 1,
            "nmeasures": 1,
            "endTick": 1920,
            "sourceFingerprint": "source-fingerprint",
        },
    }


def invoke(tool, arguments, broker=None):
    broker = broker or Broker()
    mcp = FastMCP("contract-test")
    setup_notation_revision_tools(mcp, broker)

    async def call():
        async with Client(mcp) as client:
            return await client.call_tool(tool, arguments, raise_on_error=False)

    return broker, asyncio.run(call())


def test_valid_plan_canonicalizes_tracks_and_preserves_note_properties():
    original = plan()
    normalized = validate_notation_plan(original)
    assert original["sources"][0]["voice"] == 1
    assert [source["voice"] for source in normalized["sources"]] == [0, 1]
    assert normalized["targets"] == original["targets"]
    broker, result = invoke("apply_notation_plan", {"plan": original})
    assert not result.is_error
    assert broker.calls == [("apply_notation_plan", normalized)]


@pytest.mark.parametrize(
    "path,value",
    [
        (("expected", "scoreId"), "another-score"),
        (("expected", "nstaves"), True),
        (("expected", "endTick"), 1920.0),
        (("expected", "sourceFingerprint"), ""),
        (("sources", 0, "voice"), 4),
        (("sources", 0, "staff"), "0"),
        (("targets", 0, "voice"), 2),
        (("targets", 0, "events", 0, "tick"), 1),
        (("targets", 0, "events", 1, "tick"), 479),
        (("targets", 0, "events", 1, "durationTicks"), 481),
        (("targets", 0, "events", 2, "durationTicks"), 480),
        (("targets", 0, "events", 0, "notes", 0, "pitch"), True),
        (("targets", 0, "events", 0, "notes", 0, "pitch"), 128),
        (("targets", 0, "events", 0, "notes", 0, "tpc1"), 34),
        (("targets", 0, "events", 0, "notes", 0, "userVelocity"), 128),
        (("targets", 0, "events", 0, "notes", 0, "veloType"), 2),
        (("targets", 0, "events", 0, "notes", 0, "tieForward"), 1),
        (("targets", 0, "events", 1, "notes", 0, "tpc1"), 2),
        (("targets", 0, "events", 1, "notes", 0, "tieForward"), True),
    ],
)
def test_invalid_plan_never_dispatches(path, value):
    invalid = plan()
    parent = invalid
    for key in path[:-1]:
        parent = parent[key]
    parent[path[-1]] = value
    broker, result = invoke("apply_notation_plan", {"plan": invalid})
    assert result.is_error
    assert not broker.calls


@pytest.mark.parametrize(
    "mutation",
    [
        lambda p: p.update(appendParts=[{"instrumentId": "piano"}]),
        lambda p: p["sources"].append(deepcopy(p["sources"][0])),
        lambda p: p["targets"].append(deepcopy(p["targets"][0])),
        lambda p: p["targets"][0]["events"][0]["notes"].append(
            deepcopy(p["targets"][0]["events"][0]["notes"][0])
        ),
        lambda p: p["targets"][0]["events"][0]["notes"][0].pop("userVelocity"),
        lambda p: p["targets"][0]["events"][0]["notes"][0].update(
            tieBack=False
        ),
        lambda p: p["sources"].pop(),
        lambda p: p["targets"][0]["events"].pop(),
    ],
)
def test_missing_data_unknown_fields_and_ambiguous_writes_never_dispatch(
    mutation,
):
    invalid = plan()
    mutation(invalid)
    broker, result = invoke("apply_notation_plan", {"plan": invalid})
    assert result.is_error
    assert not broker.calls


def test_explicit_selection_is_required_even_if_broker_could_autoselect():
    broker = Broker()
    broker.selected_instance = None
    broker, result = invoke("apply_notation_plan", {"plan": plan()}, broker)
    assert result.is_error and not broker.calls


def test_read_is_canonical_and_nonmutating():
    broker, result = invoke(
        "read_notation_events",
        {"sources": [{"staff": 0, "voice": 2}, {"staff": 0, "voice": 0}]},
    )
    assert not result.is_error
    assert broker.calls == [
        (
            "read_notation_events",
            {"sources": [{"staff": 0, "voice": 0}, {"staff": 0, "voice": 2}]},
        )
    ]


@pytest.mark.parametrize(
    "sources",
    [
        [],
        [{"staff": -1, "voice": 0}],
        [{"staff": 0, "voice": False}],
        [{"staff": 0, "voice": 0, "clear": True}],
    ],
)
def test_invalid_reads_never_dispatch(sources):
    broker, result = invoke("read_notation_events", {"sources": sources})
    assert result.is_error and not broker.calls


def test_part_arrangement_permutation_and_names_dispatch():
    arrangement = {
        "expected": {"scoreId": "test-score", "nstaves": 3, "nmeasures": 95},
        "order": [1, 0],
        "names": [{"partIndex": 0, "longName": "ピアノ", "shortName": "Pno."}],
    }
    broker, result = invoke("arrange_notation_parts", {"plan": arrangement})
    assert not result.is_error
    assert broker.calls == [("arrange_notation_parts", arrangement)]


@pytest.mark.parametrize(
    "updates",
    [
        {},
        {"order": [0, 0]},
        {"order": [0, 2]},
        {"order": [False]},
        {"names": []},
        {
            "names": [
                {
                    "partIndex": 0,
                    "longName": "x",
                    "shortName": "x",
                    "instrumentId": "piano",
                }
            ]
        },
    ],
)
def test_invalid_arrangements_reject_before_dispatch(updates):
    arrangement = {
        "expected": {"scoreId": "test-score", "nstaves": 3, "nmeasures": 95},
        **updates,
    }
    broker, result = invoke("arrange_notation_parts", {"plan": arrangement})
    assert result.is_error and not broker.calls


def test_arrangement_does_not_mutate_input():
    arrangement = {
        "expected": {"scoreId": "test-score", "nstaves": 2, "nmeasures": 1},
        "order": [1, 0],
    }
    copy = deepcopy(arrangement)
    result = validate_part_arrangement(arrangement)
    result["order"].reverse()
    assert arrangement == copy


def layout_plan():
    return {
        "expected": {
            "scoreId": "test-score",
            "nstaves": 9,
            "nmeasures": 95,
            "sourceFingerprint": "full-score-fingerprint",
        },
        "initialKeys": [
            {"staff": 3, "key": -3},
            {"staff": 4, "key": -3},
            {"staff": 6, "key": -3},
        ],
        "title": {
            "expectedText": "プレゼント · 修订版3",
            "newText": "プレゼント · 修订版4",
        },
    }


@pytest.mark.parametrize("only", [None, "title", "initialKeys"])
def test_valid_layout_operations_preserve_exact_target_and_text(only):
    layout = layout_plan()
    if only is not None:
        layout = {"expected": layout["expected"], only: layout[only]}
    broker, result = invoke("finish_notation_layout", {"plan": layout})
    assert not result.is_error
    assert broker.calls == [("finish_notation_layout", layout)]


def test_layout_fingerprint_is_optional_and_validation_does_not_alias_input():
    layout = layout_plan()
    layout["expected"].pop("sourceFingerprint")
    original = deepcopy(layout)
    normalized = validate_notation_layout(layout)
    normalized["initialKeys"][0]["key"] = 2
    normalized["title"]["newText"] = "changed"
    assert layout == original


def test_explicit_expected_key_is_preserved_for_native_compare_before_replacement():
    layout = layout_plan()
    for item in layout["initialKeys"]:
        item["expectedKey"] = 0
    broker, result = invoke("finish_notation_layout", {"plan": layout})
    assert not result.is_error
    assert broker.calls == [("finish_notation_layout", layout)]
    assert all(
        item["expectedKey"] == 0 for item in broker.calls[0][1]["initialKeys"]
    )


@pytest.mark.parametrize(
    "path,value",
    [
        (("expected", "scoreId"), "different-score"),
        (("expected", "sourceFingerprint"), ""),
        (("expected", "sourceFingerprint"), False),
        (("initialKeys", 0, "staff"), -1),
        (("initialKeys", 0, "staff"), 9),
        (("initialKeys", 0, "staff"), True),
        (("initialKeys", 0, "key"), -8),
        (("initialKeys", 0, "key"), 8),
        (("initialKeys", 0, "key"), -3.0),
        (("initialKeys", 0, "key"), False),
        (("initialKeys", 0, "expectedKey"), -8),
        (("initialKeys", 0, "expectedKey"), 8),
        (("initialKeys", 0, "expectedKey"), 0.0),
        (("initialKeys", 0, "expectedKey"), False),
        (("initialKeys", 0, "expectedKey"), "0"),
        (("title", "expectedText"), ""),
        (("title", "newText"), ""),
        (("title", "newText"), "title\x00"),
    ],
)
def test_invalid_layout_rejected_before_native_dispatch(path, value):
    invalid = layout_plan()
    parent = invalid
    for key in path[:-1]:
        parent = parent[key]
    parent[path[-1]] = value
    broker, result = invoke("finish_notation_layout", {"plan": invalid})
    assert result.is_error and not broker.calls


@pytest.mark.parametrize(
    "mutation",
    [
        lambda p: p["initialKeys"].append(deepcopy(p["initialKeys"][0])),
        lambda p: p["initialKeys"][0].update(tick=480),
        lambda p: p["initialKeys"].clear(),
        lambda p: p["title"].pop("expectedText"),
        lambda p: p["title"].update(replaceAll=True),
        lambda p: (p.pop("initialKeys"), p.pop("title")),
    ],
)
def test_ambiguous_layout_or_unsupported_edits_never_dispatch(mutation):
    invalid = layout_plan()
    mutation(invalid)
    broker, result = invoke("finish_notation_layout", {"plan": invalid})
    assert result.is_error and not broker.calls
