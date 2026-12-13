"""Verify independent voices in a newly created disposable piano score.

Run with the checkout's Python after installing the current QML plugin. All
edits target the new score; existing MuseScore windows are never selected. The
report is updated after every call, including rejected edits and failures.
"""

import asyncio
import hashlib
import json
import os
import sys
import traceback
import uuid
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

from fastmcp import Client
from fastmcp.client.transports import StdioTransport

QUARTER = {"numerator": 1, "denominator": 4}
EIGHTH = {"numerator": 1, "denominator": 8}
HALF = {"numerator": 1, "denominator": 2}
WHOLE = {"numerator": 1, "denominator": 1}


def unwrap(payload: dict) -> dict:
    """The bridge's result envelope is separate from FastMCP's result."""
    while isinstance(payload, dict) and isinstance(payload.get("result"), dict):
        payload = payload["result"]
    return payload


def failed(payload: dict) -> bool:
    """Check both the MCP response and any wrapped plugin result for errors."""
    if not isinstance(payload, dict):
        return True
    if (
        payload.get("error")
        or payload.get("status") == "error"
        or payload.get("success") is False
    ):
        return True
    return isinstance(payload.get("result"), dict) and failed(payload["result"])


def events(payload: dict, measure: int) -> list:
    """Return a single measure’s voice events in tick order."""
    measures = payload["measures"]
    selected = [item for item in measures if item["measure"] == measure]
    assert len(selected) == 1, payload
    return sorted(selected[0]["elements"], key=lambda item: item["startTick"])


def signature(elements: list) -> list:
    """Ignore track labels when comparing the contents of exchanged voices."""
    return [
        (
            item["name"],
            item["startTick"],
            item["durationTicks"],
            tuple(sorted(note["pitchMidi"] for note in item.get("notes", []))),
        )
        for item in elements
    ]


def chords(payload: dict, measure: int) -> list:
    """Extract the chord signatures in one measure."""
    return [
        item
        for item in signature(events(payload, measure))
        if item[0] == "Chord"
    ]


def native_voice_pitches(path: Path) -> dict:
    """Inspect saved MSCX directly to prove voices survived native saving."""
    with zipfile.ZipFile(path) as archive:
        names = [name for name in archive.namelist() if name.endswith(".mscx")]
        assert len(names) == 1, names
        root = ET.fromstring(archive.read(names[0]))
    result = {}
    for staff_index, staff in enumerate(root.findall("./Score/Staff")):
        for measure_index, measure in enumerate(staff.findall("Measure"), 1):
            for voice_index, voice in enumerate(measure.findall("voice"), 1):
                result[f"{staff_index}:{measure_index}:{voice_index}"] = [
                    int(note.text)
                    for note in voice.findall("./Chord/Note/pitch")
                ]
    return result


def created_processes(path: Path) -> list:
    """Record only processes whose command line contains this unique path."""
    if os.name != "nt":
        return []
    import pythoncom
    import win32com.client

    pythoncom.CoInitialize()
    service = processes = None
    try:
        service = win32com.client.GetObject(
            r"winmgmts:{impersonationLevel=impersonate}!\\.\root\cimv2"
        )
        processes = service.ExecQuery(
            "SELECT ProcessId,CommandLine FROM Win32_Process WHERE Name LIKE 'MuseScore%'"
        )
        expected = str(path).replace("\\", "/").casefold()
        return [
            {"pid": int(process.ProcessId), "command_line": process.CommandLine}
            for process in processes
            if expected
            in (process.CommandLine or "").replace("\\", "/").casefold()
        ]
    finally:
        processes = service = None
        pythoncom.CoUninitialize()


async def main() -> None:
    """Check native voice edits and their saved representation."""
    root = Path(__file__).resolve().parents[1]
    output = root / "verification" / ("voices-" + uuid.uuid4().hex)
    output.mkdir(parents=True)
    report_path = output / "report.json"
    report = {
        "directory": str(output),
        "passed": False,
        "calls": [],
        "checks": {},
    }

    def persist() -> None:
        report_path.write_text(
            json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
        )

    def check(name: str) -> None:
        report["checks"][name] = True
        persist()

    persist()
    print(
        json.dumps({"report": str(report_path)}, ensure_ascii=False), flush=True
    )
    transport = StdioTransport(
        command=sys.executable,
        args=["-X", "utf8", str(root / "server.py")],
        env={"MUSESCORE_EXPORT_DIRS": str(output)}
        | {
            key: os.environ[key]
            for key in (
                "MUSESCORE_EXECUTABLE",
                "PYTHONUTF8",
                "PYTHONIOENCODING",
            )
            if key in os.environ
        },
        keep_alive=False,
        log_file=output / "mcp.log",
    )
    try:
        async with Client(transport, timeout=100) as mcp:

            async def call(
                name: str, *, reject: bool = False, **arguments: object
            ) -> dict:
                entry = {
                    "tool": name,
                    "arguments": arguments,
                    "expect_rejected": reject,
                }
                report["calls"].append(entry)
                persist()
                try:
                    result = await mcp.call_tool(
                        name, arguments, raise_on_error=False
                    )
                    payload = result.data
                    entry["result"] = payload
                    entry["is_error"] = result.is_error
                    if result.is_error:
                        entry["content"] = [
                            getattr(item, "text", str(item))
                            for item in result.content
                        ]
                    rejected = result.is_error or failed(payload)
                    assert rejected == reject, entry
                    print(
                        json.dumps(
                            {"tool": name, "rejected": rejected},
                            ensure_ascii=False,
                        ),
                        flush=True,
                    )
                    return unwrap(payload)
                except BaseException as exc:
                    entry["exception"] = repr(exc)
                    raise
                finally:
                    persist()

            available = {tool.name for tool in await mcp.list_tools()}
            required = {
                "create_score",
                "get_voice_content",
                "add_voice_note",
                "add_voice_rest",
                "exchange_voices",
                "create_voice",
                "clear_voice",
                "undo",
            }
            assert required <= available, sorted(required - available)
            report["tools"] = sorted(available)
            report["initial_instances"] = await call("list_musescore_instances")
            created = await call(
                "create_score",
                title="MCP 四声部复调验证",
                instruments=["piano"],
                measures=3,
                time_signature="4/4",
                key_signature=0,
                path=str(output / "四声部复调.mscz"),
            )
            report["created"] = created
            report["created_processes"] = await asyncio.to_thread(
                created_processes, Path(created["path"])
            )
            persist()
            assert created["ready"], created
            instance_id = created["instance_id"]
            original = Path(created["path"])
            await call("select_musescore_instance", instance_id=instance_id)

            async def content(staff: int, voice: int) -> dict:
                return await call(
                    "get_voice_content",
                    staff=staff,
                    voice=voice,
                    first_measure=1,
                    last_measure=None,
                )

            async def snapshot() -> dict:
                # Serial reads avoid obscuring the first failure in the report.
                return {
                    f"{staff}:{voice}": await content(staff, voice)
                    for staff in (0, 1)
                    for voice in (1, 2, 3, 4)
                }

            async def note(
                staff: int,
                voice: int,
                measure: int,
                pitch: int,
                ticks: int,
                duration: dict,
                chord: bool = False,
            ) -> dict:
                return await call(
                    "add_voice_note",
                    staff=staff,
                    voice=voice,
                    measure=measure,
                    pitch=pitch,
                    offset_ticks=ticks,
                    duration=duration,
                    add_to_chord=chord,
                )

            # MuseScore may mark a just-opened native file modified while
            # initializing layout; explicitly establish a clean read baseline.
            report["baseline_saved"] = await call(
                "save_score", instance_id=instance_id
            )
            initial_info = await call(
                "get_score_file_info", instance_id=instance_id
            )
            assert initial_info["modified"] is False, initial_info
            initial = await snapshot()
            assert len(initial["0:1"]["measures"]) == 3
            assert (await call("get_score_file_info", instance_id=instance_id))[
                "modified"
            ] is False
            check("read_does_not_dirty_new_score")

            # Piano's lower staff is independent of every upper-staff voice.
            await note(1, 1, 1, 36, 0, WHOLE)
            for ticks, pitch in zip((0, 480, 960, 1440), (60, 62, 64, 65)):
                await note(0, 1, 1, pitch, ticks, QUARTER)
            await note(0, 1, 1, 64, 0, QUARTER, chord=True)
            for ticks, pitch in ((0, 55), (960, 57)):
                await note(0, 2, 1, pitch, ticks, HALF)
            await note(0, 3, 1, 48, 0, WHOLE)
            # Replace a real note with a rest so the rest edit is observable.
            await note(0, 4, 1, 74, 0, QUARTER)
            await call(
                "add_voice_rest",
                staff=0,
                voice=4,
                measure=1,
                offset_ticks=0,
                duration=QUARTER,
            )
            await note(0, 4, 1, 72, 480, QUARTER)
            # Distinct later-measure sentinels test the exchange range boundary.
            await note(0, 2, 2, 59, 0, WHOLE)
            await note(0, 3, 2, 50, 0, WHOLE)
            # These off-beat positions have no preexisting segment in any voice.
            await note(0, 4, 3, 76, 240, EIGHTH)
            await note(0, 4, 3, 77, 720, EIGHTH)

            written = await snapshot()
            report["written"] = written
            assert chords(written["0:1"], 1) == [
                ("Chord", 0, 480, (60, 64)),
                ("Chord", 480, 480, (62,)),
                ("Chord", 960, 480, (64,)),
                ("Chord", 1440, 480, (65,)),
            ]
            assert chords(written["0:2"], 1) == [
                ("Chord", 0, 960, (55,)),
                ("Chord", 960, 960, (57,)),
            ]
            assert chords(written["0:3"], 1) == [("Chord", 0, 1920, (48,))]
            assert chords(written["0:4"], 1) == [("Chord", 480, 480, (72,))]
            assert ("Rest", 0, 480, ()) in signature(events(written["0:4"], 1))
            assert chords(written["1:1"], 1) == [("Chord", 0, 1920, (36,))]
            assert chords(written["0:4"], 3) == [
                ("Chord", 4080, 240, (76,)),
                ("Chord", 4560, 240, (77,)),
            ]
            assert signature(events(written["0:1"], 3)) == signature(
                events(initial["0:1"], 3)
            )
            for staff in (0, 1):
                for voice in (1, 2, 3, 4):
                    for measure in written[f"{staff}:{voice}"]["measures"]:
                        for item in measure["elements"]:
                            assert (
                                item["staff"] == staff
                                and item["voice"] == voice
                            ), item
                            assert item["track"] == staff * 4 + voice - 1, item
            check("four_independent_voices_chords_rests_and_staff_isolation")
            check("offbeat_positions_in_an_initially_empty_voice")

            await call(
                "exchange_voices",
                staff=0,
                voice_a=2,
                voice_b=3,
                first_measure=1,
                last_measure=1,
            )
            exchanged = await snapshot()
            assert signature(events(exchanged["0:2"], 1)) == signature(
                events(written["0:3"], 1)
            )
            assert signature(events(exchanged["0:3"], 1)) == signature(
                events(written["0:2"], 1)
            )
            for key in written:
                for measure in (1, 2, 3):
                    if measure == 1 and key in ("0:2", "0:3"):
                        continue
                    assert signature(
                        events(exchanged[key], measure)
                    ) == signature(events(written[key], measure)), (
                        key,
                        measure,
                    )
            check("exchange_limited_to_requested_voices_staff_and_measure")
            await call("undo")
            restored = await snapshot()
            assert restored == written, (
                "One undo did not restore the complete voice snapshot"
            )
            check("exchange_is_one_undo_step")

            def assert_untouched(
                before: dict, after: dict, staff: int, voice: int, measure: int
            ) -> None:
                for key in before:
                    for number in (1, 2, 3):
                        if key == f"{staff}:{voice}" and number == measure:
                            continue
                        assert signature(
                            events(before[key], number)
                        ) == signature(events(after[key], number)), (
                            key,
                            number,
                        )

            await call(
                "create_voice",
                staff=0,
                voice=3,
                first_measure=3,
                last_measure=3,
            )
            activated = await snapshot()
            assert signature(events(activated["0:3"], 3)) == [
                ("Rest", 3840, 1920, ())
            ]
            assert_untouched(written, activated, 0, 3, 3)
            await call(
                "create_voice",
                staff=0,
                voice=4,
                first_measure=3,
                last_measure=3,
            )
            assert await snapshot() == activated, (
                "Creating an occupied voice changed its notation"
            )
            check(
                "create_voice_activates_empty_measures_and_preserves_occupied_voice"
            )
            await call(
                "clear_voice", staff=0, voice=3, first_measure=3, last_measure=3
            )
            assert await snapshot() == written, (
                "Clearing the newly created voice did not remove its explicit rest"
            )
            await call("undo")
            assert await snapshot() == activated, (
                "Undo did not restore the created voice"
            )
            await call("undo")
            assert await snapshot() == written, (
                "Undo did not restore the initially empty voice"
            )
            check("clear_created_voice_and_undo_preserve_other_voices")

            await call(
                "clear_voice", staff=0, voice=4, first_measure=3, last_measure=3
            )
            cleared = await snapshot()
            assert events(cleared["0:4"], 3) == [], (
                "Cleared secondary voice retained notation"
            )
            assert_untouched(written, cleared, 0, 4, 3)
            await note(0, 4, 3, 79, 480, QUARTER)
            reactivated = await snapshot()
            assert chords(reactivated["0:4"], 3) == [
                ("Chord", 4320, 480, (79,))
            ]
            assert_untouched(cleared, reactivated, 0, 4, 3)
            await call("undo")
            assert await snapshot() == cleared
            await call("undo")
            assert await snapshot() == written
            check(
                "clear_secondary_voice_and_write_to_reactivate_are_reversible"
            )

            await note(0, 1, 2, 81, 0, QUARTER)
            first_voice_note = await snapshot()
            await call(
                "clear_voice", staff=0, voice=1, first_measure=2, last_measure=2
            )
            first_voice_cleared = await snapshot()
            assert signature(events(first_voice_cleared["0:1"], 2)) == [
                ("Rest", 1920, 1920, ())
            ]
            assert_untouched(first_voice_note, first_voice_cleared, 0, 1, 2)
            await call("undo")
            assert await snapshot() == first_voice_note
            await call("undo")
            assert await snapshot() == written
            check("clear_primary_voice_keeps_measure_rest_and_other_voices")

            invalid = [
                {"staff": 0, "voice": 0, "measure": 1, "offset_ticks": 0},
                {"staff": 0, "voice": 5, "measure": 1, "offset_ticks": 0},
                {"staff": 2, "voice": 1, "measure": 1, "offset_ticks": 0},
                {"staff": -1, "voice": 1, "measure": 1, "offset_ticks": 0},
                {"staff": 0, "voice": 1, "measure": 4, "offset_ticks": 0},
                {"staff": 0, "voice": 1, "measure": 1, "offset_ticks": 1920},
                {"staff": 0, "voice": 1, "measure": 1, "offset_ticks": 1680},
            ]
            for arguments in invalid:
                await call(
                    "add_voice_note",
                    reject=True,
                    pitch=80,
                    duration=QUARTER,
                    add_to_chord=False,
                    **arguments,
                )
            assert await snapshot() == written, (
                "A rejected operation changed notation"
            )
            check(
                "invalid_voice_staff_measure_and_cross_bar_duration_do_not_mutate"
            )

            report["saved"] = await call("save_score", instance_id=instance_id)
            native = native_voice_pitches(original)
            report["native_voice_pitches"] = native
            assert native["0:1:1"] == [60, 64, 62, 64, 65], native
            assert native["0:1:2"] == [55, 57], native
            assert native["0:1:3"] == [48], native
            assert native["0:1:4"] == [72], native
            assert native["1:1:1"] == [36], native
            assert native["0:2:2"] == [59] and native["0:2:3"] == [50], native
            assert native["0:3:4"] == [76, 77], native
            check("four_voices_persist_in_native_mscx")

            digest = hashlib.sha256(original.read_bytes()).hexdigest()
            assert (await call("get_score_file_info", instance_id=instance_id))[
                "modified"
            ] is False
            assert await snapshot() == written
            assert (await call("get_score_file_info", instance_id=instance_id))[
                "modified"
            ] is False
            assert hashlib.sha256(original.read_bytes()).hexdigest() == digest
            check("voice_reads_preserve_saved_file_and_clean_flag")
            pdf = output / "四声部复调.pdf"
            await call("export_score", path=str(pdf), instance_id=instance_id)
            assert (
                pdf.read_bytes().startswith(b"%PDF") and pdf.stat().st_size > 0
            )
            report["pdf"] = str(pdf)
            check("polyphonic_score_exports_to_pdf")
            report["final_instances"] = await call("list_musescore_instances")
            report["passed"] = True
    except BaseException:
        report["failure"] = traceback.format_exc()
        raise
    finally:
        persist()
        print(
            json.dumps(
                {"passed": report["passed"], "report": str(report_path)},
                ensure_ascii=False,
            ),
            flush=True,
        )


if __name__ == "__main__":
    asyncio.run(main())
