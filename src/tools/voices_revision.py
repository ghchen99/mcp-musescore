"""Validated MCP operations for native MuseScore voice and release revision.

Install by importing ``setup_notation_revision_tools(mcp, client)`` alongside
the ordinary tool registrations. This module does not open, export, or save a
score. The matching QML bridge must implement the four snake_case actions.

All staff, voice, and part indices in this extension are ZERO BASED. A plan
rewrites whole tracks over the entire score, with explicit rests. Both client
and plugin bind mutations to the explicitly selected document. The plugin also
checks the source fingerprint, unsupported notation, measure boundaries, and
musical event conservation before starting its native undo transaction. Optional
releaseEdits authorize only individually identified note-end changes.
"""

from typing import Annotated, Collection, Optional

from fastmcp import FastMCP

from ..client.protocols import CommandClient

MAX_TRACKS = 1024
MAX_EVENTS = 200_000
MAX_TICKS = 100_000_000


def _object(
    value: object,
    name: str,
    required: Collection[str],
    optional: Collection[str] = (),
) -> dict:
    if type(value) is not dict:
        raise ValueError(f"{name} must be an object")
    missing = set(required) - value.keys()
    extra = value.keys() - set(required) - set(optional)
    if missing or extra:
        raise ValueError(
            f"{name}: missing keys {sorted(missing)}, unknown keys {sorted(map(str, extra))}"
        )
    return value


def _int(value: object, name: str, minimum: int, maximum: int) -> int:
    if type(value) is not int or not minimum <= value <= maximum:
        raise ValueError(
            f"{name} must be an integer from {minimum} through {maximum}"
        )
    return value


def _text(
    value: object, name: str, maximum: int = 256, allow_empty: bool = False
) -> str:
    if (
        type(value) is not str
        or len(value) > maximum
        or (not value and not allow_empty)
    ):
        raise ValueError(
            f"{name} must be {'a' if allow_empty else 'a nonempty'} string of at most {maximum} characters"
        )
    if any(ord(char) < 32 for char in value):
        raise ValueError(f"{name} must not contain control characters")
    return value


def _list(
    value: object, name: str, minimum: int = 1, maximum: int = MAX_TRACKS
) -> list:
    if type(value) is not list or not minimum <= len(value) <= maximum:
        raise ValueError(
            f"{name} must be an array with {minimum} through {maximum} items"
        )
    return value


def _tracks(value: object, name: str, nstaves: int = 256) -> list:
    value = _list(value, name)
    result, seen = [], set()
    for i, item in enumerate(value):
        label = f"{name}[{i}]"
        _object(item, label, ("staff", "voice"))
        staff = _int(item["staff"], label + ".staff", 0, nstaves - 1)
        voice = _int(item["voice"], label + ".voice", 0, 3)
        key = (staff, voice)
        if key in seen:
            raise ValueError(f"{label} duplicates track {key}")
        seen.add(key)
        result.append({"staff": staff, "voice": voice})
    return sorted(result, key=lambda item: (item["staff"], item["voice"]))


def _expected(value: object, revision: bool = False) -> dict:
    fields = ("scoreId", "nstaves", "nmeasures")
    if revision:
        fields += ("sourceFingerprint", "endTick")
    value = _object(value, "expected", fields)
    _text(value["scoreId"], "expected.scoreId")
    _int(value["nstaves"], "expected.nstaves", 1, 256)
    _int(value["nmeasures"], "expected.nmeasures", 1, 100_000)
    if revision:
        _text(value["sourceFingerprint"], "expected.sourceFingerprint", 512)
        _int(value["endTick"], "expected.endTick", 1, MAX_TICKS)
    return dict(value)


def validate_read_sources(sources: list | None = None) -> dict:
    """Canonicalize the requested track set without guessing score contents."""
    return {} if sources is None else {"sources": _tracks(sources, "sources")}


def validate_notation_plan(plan: dict) -> dict:
    """Reject malformed or ambiguous whole-score plans before any dispatch.

    Reading and comparing real source events belongs to the native plugin. This
    validator additionally requires targets to be fingerprinted sources,
    contiguous explicit coverage, unique chord pitches, and valid tie edges.
    Optional releaseEdits explicitly authorize individual end-time changes. They
    cannot alter an attack, pitch, spelling, velocity, or track assignment. The
    plugin compares each old end against the real fingerprinted source.
    """
    _object(plan, "plan", ("sources", "targets", "expected"), ("releaseEdits",))
    expected = _expected(plan["expected"], revision=True)
    sources = _tracks(plan["sources"], "sources", expected["nstaves"])
    source_keys = {(item["staff"], item["voice"]) for item in sources}
    _list(plan["targets"], "targets")
    targets, target_keys, count = [], set(), 0
    for ti, target in enumerate(plan["targets"]):
        label = f"targets[{ti}]"
        _object(target, label, ("staff", "voice", "events"))
        staff = _int(
            target["staff"], label + ".staff", 0, expected["nstaves"] - 1
        )
        voice = _int(target["voice"], label + ".voice", 0, 3)
        key = (staff, voice)
        if key in target_keys:
            raise ValueError(f"{label} duplicates target track {key}")
        if key not in source_keys:
            raise ValueError(
                f"{label} must be included in sources so its contents are fingerprinted"
            )
        target_keys.add(key)
        _list(target["events"], label + ".events", maximum=MAX_EVENTS)
        count += len(target["events"])
        if count > MAX_EVENTS:
            raise ValueError(
                f"plan must contain at most {MAX_EVENTS} events in total"
            )
        cursor, events = 0, []
        for ei, event in enumerate(target["events"]):
            elabel = f"{label}.events[{ei}]"
            _object(event, elabel, ("tick", "durationTicks", "notes"))
            tick = _int(
                event["tick"], elabel + ".tick", 0, expected["endTick"] - 1
            )
            duration = _int(
                event["durationTicks"],
                elabel + ".durationTicks",
                1,
                expected["endTick"],
            )
            if tick != cursor:
                raise ValueError(
                    f"{elabel}: expected tick {cursor}; include explicit rests and do not overlap events"
                )
            cursor = tick + duration
            if cursor > expected["endTick"]:
                raise ValueError(f"{elabel} extends past expected.endTick")
            _list(event["notes"], elabel + ".notes", minimum=0, maximum=128)
            notes, pitches = [], set()
            for ni, note in enumerate(event["notes"]):
                nlabel = f"{elabel}.notes[{ni}]"
                _object(
                    note,
                    nlabel,
                    (
                        "pitch",
                        "tpc1",
                        "tpc2",
                        "userVelocity",
                        "veloType",
                        "tieForward",
                    ),
                )
                pitch = _int(note["pitch"], nlabel + ".pitch", 0, 127)
                if pitch in pitches:
                    raise ValueError(
                        f"{elabel} contains duplicate pitch {pitch}; simultaneous unisons need separate tracks"
                    )
                pitches.add(pitch)
                _int(note["tpc1"], nlabel + ".tpc1", -1, 33)
                _int(note["tpc2"], nlabel + ".tpc2", -1, 33)
                _int(note["userVelocity"], nlabel + ".userVelocity", -127, 127)
                _int(note["veloType"], nlabel + ".veloType", 0, 1)
                if type(note["tieForward"]) is not bool:
                    raise ValueError(f"{nlabel}.tieForward must be a boolean")
                notes.append(dict(note))
            events.append(
                {"tick": tick, "durationTicks": duration, "notes": notes}
            )
        if cursor != expected["endTick"]:
            raise ValueError(
                f"{label} stops at tick {cursor}, not expected.endTick {expected['endTick']}"
            )
        for ei, event in enumerate(events):
            following = (
                {note["pitch"]: note for note in events[ei + 1]["notes"]}
                if ei + 1 < len(events)
                else {}
            )
            for note in event["notes"]:
                if note["tieForward"]:
                    end = following.get(note["pitch"])
                    if end is None or any(
                        end[field] != note[field] for field in ("tpc1", "tpc2")
                    ):
                        raise ValueError(
                            f"{label}.events[{ei}]: tie from pitch {note['pitch']} requires an adjacent note with matching pitch and spelling"
                        )
        targets.append({"staff": staff, "voice": voice, "events": events})
    result = {
        "sources": sources,
        "targets": sorted(
            targets, key=lambda item: (item["staff"], item["voice"])
        ),
        "expected": expected,
    }
    if "releaseEdits" in plan:
        if target_keys != source_keys:
            raise ValueError(
                "releaseEdits requires exactly the same source and target tracks"
            )
        _list(plan["releaseEdits"], "releaseEdits", maximum=MAX_EVENTS)
        changes, seen = [], set()
        for i, item in enumerate(plan["releaseEdits"]):
            label = f"releaseEdits[{i}]"
            _object(
                item,
                label,
                (
                    "staff",
                    "voice",
                    "startTick",
                    "pitch",
                    "oldEndTick",
                    "newEndTick",
                ),
            )
            staff = _int(
                item["staff"], label + ".staff", 0, expected["nstaves"] - 1
            )
            voice = _int(item["voice"], label + ".voice", 0, 3)
            if (staff, voice) not in source_keys:
                raise ValueError(f"{label} refers to a track outside sources")
            start = _int(
                item["startTick"],
                label + ".startTick",
                0,
                expected["endTick"] - 1,
            )
            pitch = _int(item["pitch"], label + ".pitch", 0, 127)
            old_end = _int(
                item["oldEndTick"],
                label + ".oldEndTick",
                start + 1,
                expected["endTick"],
            )
            new_end = _int(
                item["newEndTick"],
                label + ".newEndTick",
                start + 1,
                expected["endTick"],
            )
            if old_end == new_end:
                raise ValueError(f"{label} does not change the release")
            key = (staff, voice, start, pitch)
            if key in seen:
                raise ValueError(f"{label} repeats a note attack")
            seen.add(key)
            changes.append(dict(item))
        result["releaseEdits"] = sorted(
            changes,
            key=lambda item: (
                item["staff"],
                item["voice"],
                item["startTick"],
                item["pitch"],
            ),
        )
    return result


def validate_part_arrangement(plan: dict) -> dict:
    """Validate part order and displayed instrument names; no file writes."""
    _object(plan, "plan", ("expected",), ("order", "names"))
    expected = _expected(plan["expected"])
    result = {"expected": expected}
    if "order" not in plan and "names" not in plan:
        raise ValueError("plan must include order or names")
    if "order" in plan:
        order = _list(plan["order"], "order", maximum=expected["nstaves"])
        for i, part in enumerate(order):
            _int(part, f"order[{i}]", 0, len(order) - 1)
        if len(set(order)) != len(order):
            raise ValueError(
                "order must be a permutation of original zero-based part indices"
            )
        result["order"] = list(order)
    if "names" in plan:
        names = _list(plan["names"], "names", maximum=expected["nstaves"])
        seen, result["names"] = set(), []
        for i, item in enumerate(names):
            label = f"names[{i}]"
            _object(item, label, ("partIndex", "longName", "shortName"))
            _int(
                item["partIndex"],
                label + ".partIndex",
                0,
                expected["nstaves"] - 1,
            )
            if item["partIndex"] in seen:
                raise ValueError(
                    f"{label} repeats partIndex {item['partIndex']}"
                )
            seen.add(item["partIndex"])
            _text(item["longName"], label + ".longName", 512)
            _text(
                item["shortName"], label + ".shortName", 512, allow_empty=True
            )
            result["names"].append(dict(item))
    return result


def validate_notation_layout(plan: dict) -> dict:
    """Validate a narrowly targeted initial-key and title update."""
    _object(plan, "plan", ("expected",), ("initialKeys", "title"))
    _object(
        plan["expected"],
        "expected",
        ("scoreId", "nstaves", "nmeasures"),
        ("sourceFingerprint",),
    )
    expected = _expected(
        {
            key: plan["expected"][key]
            for key in ("scoreId", "nstaves", "nmeasures")
        }
    )
    if "sourceFingerprint" in plan["expected"]:
        expected["sourceFingerprint"] = _text(
            plan["expected"]["sourceFingerprint"],
            "expected.sourceFingerprint",
            512,
        )
    result = {"expected": expected}
    if "initialKeys" not in plan and "title" not in plan:
        raise ValueError("plan must include initialKeys or title")
    if "initialKeys" in plan:
        keys = _list(
            plan["initialKeys"], "initialKeys", maximum=expected["nstaves"]
        )
        seen, result["initialKeys"] = set(), []
        for i, item in enumerate(keys):
            label = f"initialKeys[{i}]"
            _object(item, label, ("staff", "key"), ("expectedKey",))
            _int(item["staff"], label + ".staff", 0, expected["nstaves"] - 1)
            _int(item["key"], label + ".key", -7, 7)
            if "expectedKey" in item:
                _int(item["expectedKey"], label + ".expectedKey", -7, 7)
            if item["staff"] in seen:
                raise ValueError(f"{label} repeats staff {item['staff']}")
            seen.add(item["staff"])
            result["initialKeys"].append(dict(item))
    if "title" in plan:
        _object(plan["title"], "title", ("expectedText", "newText"))
        _text(plan["title"]["expectedText"], "title.expectedText", 2048)
        _text(plan["title"]["newText"], "title.newText", 2048)
        result["title"] = dict(plan["title"])
    return result


def _selected(client: CommandClient, expected: dict | None = None) -> None:
    if not getattr(client, "selected_instance", None) or not getattr(
        client, "selected_score", None
    ):
        raise ValueError(
            "Explicitly select a connected MuseScore instance before using notation revision tools"
        )
    if (
        expected is not None
        and getattr(client, "selected_score", None) != expected["scoreId"]
    ):
        raise ValueError(
            "expected.scoreId differs from the explicitly selected document; no command was sent"
        )


def setup_notation_revision_tools(mcp: FastMCP, client: CommandClient) -> None:
    """Register tools against an existing MultiMuseScoreClient selection."""

    @mcp.tool(
        description=(
            "Read native notation events for selected whole tracks in the explicitly selected score. "
            "Staff and voice indices are 0-based (voices 0–3). Omit sources to read every track. "
            "Returns individual-note tieBack/tieForward, pitch spelling tpc1/tpc2, velocity, "
            "measures, part metadata, endTick and a sourceFingerprint for a later revision plan. "
            "Reports unsupported notation. Does not edit or save."
        ),
        tags={"voices", "score"},
        annotations={"readOnlyHint": True},
    )
    async def read_notation_events(
        sources: Annotated[
            Optional[list[dict]],
            "Whole tracks as [{staff: 0-based, voice: 0–3}]; omit for all",
        ] = None,
    ):
        params = validate_read_sources(sources)
        _selected(client)
        return await client.send_command("read_notation_events", params)

    @mcp.tool(
        description=(
            "Apply an audited whole-score native voice merge or cross-staff redistribution as one undo step. "
            "Staff and voice indices are 0-based (voices 0–3). First read_notation_events for exactly "
            "the sources, including every target track. plan contains sources [{staff,voice}], targets "
            "[{staff,voice,events:[{tick,durationTicks,notes:[{pitch,tpc1,tpc2,userVelocity,veloType,tieForward}]}]}], "
            "and expected {scoreId,nstaves,nmeasures,endTick,sourceFingerprint}. Events explicitly cover "
            "each target from tick 0 through endTick; empty notes is a rest. Sources not listed as targets "
            "are cleared. Native checks reject stale state, tuplets, grace notes, lyrics, unsupported "
            "spanners or markings, and changes to musical onset/end/pitch/spelling/attack velocity. "
            "Optional releaseEdits [{staff,voice,startTick,pitch,oldEndTick,newEndTick}] allows only "
            "those explicit note-end changes; with this field source/target track sets must match, "
            "and all attacks, pitches, spelling, velocities, and other note ends remain exact. "
            "Ties are rebuilt and verified individually. Requires the matching native bridge. "
            "Does not save. Never retry an uncertain edit result before reading the score."
        ),
        tags={"voices", "notes"},
        annotations={"destructiveHint": True},
    )
    async def apply_notation_plan(
        plan: Annotated[
            dict,
            "Validated whole-score native revision plan; indices are 0-based",
        ],
    ):
        params = validate_notation_plan(plan)
        _selected(client, params["expected"])
        return await client.send_command("apply_notation_plan", params)

    @mcp.tool(
        description=(
            "Arrange native score parts and set their displayed long and short instrument names. "
            "plan has expected {scoreId,nstaves,nmeasures} and order (a permutation of all original "
            "0-based part indices) and/or names [{partIndex,longName,shortName}]. Name indices refer "
            "to parts before reordering. Native part count and identity checks precede the edit. "
            "Does not change note contents or save. Never retry an uncertain result without reading."
        ),
        tags={"voices", "instruments"},
        annotations={"destructiveHint": True},
    )
    async def arrange_notation_parts(
        plan: Annotated[
            dict,
            "Part order and displayed instrument name plan with expected score identity",
        ],
    ):
        params = validate_part_arrangement(plan)
        _selected(client, params["expected"])
        return await client.send_command("arrange_notation_parts", params)

    @mcp.tool(
        description=(
            "Finish a native score's initial key signatures and visible title without changing notes. "
            "plan has expected {scoreId,nstaves,nmeasures,sourceFingerprint?}, optional initialKeys [{staff,key,expectedKey?}], and/or "
            "title {expectedText,newText}; at least one operation is required. Staff indices are "
            "0-based and key is the signed number of accidentals (-7 to 7). Initial keys apply only "
            "at tick 0: insert a missing signature or skip one already equal; changing a different "
            "existing key requires expectedKey. Whenever expectedKey is supplied it must match "
            "the current native key, including an implicit initial key if no signature exists. Optional "
            "sourceFingerprint must be from a full-score read. "
            "The title operation requires an existing unique title with exactly matching "
            "expectedText. Native checks bind the operation to the selected score and verify note "
            "contents remain unchanged. Does not save. Never retry uncertain results without reading."
        ),
        tags={"score", "layout"},
        annotations={"destructiveHint": True},
    )
    async def finish_notation_layout(
        plan: Annotated[
            dict,
            "Initial key signatures and exact title replacement with expected score identity",
        ],
    ):
        params = validate_notation_layout(plan)
        _selected(client, params["expected"])
        return await client.send_command("finish_notation_layout", params)
