"""File lifecycle checks never launch a real MuseScore process."""

import asyncio
import os
import subprocess
import xml.etree.ElementTree as ET
from pathlib import Path
from types import SimpleNamespace

import pytest

from src.files import creation
from src.files.creation import ScoreLauncher, _blank_score


class Client:
    selected_instance = "user-editing"
    selected_score = "user-document"

    def __init__(self, instances=None):
        self.instances = instances or []
        self.ensure_count = 0

    async def ensure_broker(self):
        self.ensure_count += 1
        await asyncio.sleep(0)

    async def list_instances(self):
        return {"instances": list(self.instances)}


@pytest.fixture
def launcher(tmp_path, monkeypatch):
    executable = tmp_path / "MuseScore test.exe"
    executable.write_bytes(b"not executable")
    client = Client()
    service = ScoreLauncher(
        client, executable, tmp_path / "runtime", 0.1, 0.001
    )
    launches = []

    def launch(arguments, **kwargs):
        launches.append((arguments, kwargs))
        path = Path(arguments[1])
        client.instances.append(
            {
                "instance_id": "instance-" + path.name,
                "scoreId": "score-" + path.name,
                "name": path.stem,
            }
        )

    monkeypatch.setattr(creation.subprocess, "Popen", launch)

    async def fake_application_launch(path, executable):
        # Opening tests exercise discovery with a mocked process boundary.
        # The Windows independent-launch helper has its own contract tests.
        creation.subprocess.Popen(
            [str(executable), str(path)], stdin=subprocess.DEVNULL
        )

    monkeypatch.setattr(service, "_launch_application", fake_application_launch)
    monkeypatch.setattr(service, "launches", launches, raising=False)
    return service


def test_blank_piano_and_ensemble_xml_semantics():
    root = _blank_score(
        "室内乐", ["piano", "violin", "viola", "cello", "flute"], 3, "7/8", -3
    ).getroot()
    assert root is not None
    assert len(root.findall("part")) == 5
    piano = root.find("part")
    assert piano is not None
    assert piano.findtext("measure/attributes/staves") == "2"
    assert piano.findtext("measure/attributes/key/fifths") == "-3"
    assert [
        (c.findtext("sign"), c.findtext("line"))
        for c in piano.findall("measure/attributes/clef")
    ] == [("G", "2"), ("F", "4")]
    for part in root.findall("part"):
        measures = part.findall("measure")
        assert len(measures) == 3
        for measure in measures:
            notes = measure.findall("note")
            assert len(notes) == (2 if part is piano else 1)
            assert all(
                (rest := n.find("rest")) is not None
                and rest.get("measure") == "yes"
                for n in notes
            )
            assert all(n.findtext("duration") == "28" for n in notes)
            if part is piano:
                assert measure.findtext("backup/duration") == "28"
                assert [n.findtext("staff") for n in notes] == ["1", "2"]
    assert (
        root.findall("part")[2].findtext("measure/attributes/clef/sign") == "C"
    )
    assert root.findtext("movement-title") == "室内乐"


def test_unicode_title_is_escaped_and_cannot_inject_xml():
    title = '测试 <part id="evil"> & </work-title> 🎵'
    element = _blank_score(title, None, 1, "1/32", 7).getroot()
    assert element is not None
    xml = ET.tostring(element, encoding="utf-8")
    root = ET.fromstring(xml)
    assert root.findtext("work/work-title") == title
    assert len(root.findall("part")) == 1
    assert root.findtext("part/measure/note/duration") == "1"


@pytest.mark.parametrize(
    "kwargs",
    [
        {"title": ""},
        {"title": "bad\x00title"},
        {"title": "x" * 513},
        {"measures": 0},
        {"measures": 1001},
        {"measures": True},
        {"measures": 1.5},
        {"instruments": []},
        {"instruments": ["piano"] * 17},
        {"instruments": "piano"},
        {"instruments": ["trumpet"]},
        {"instruments": [None]},
        {"time_signature": "0/4"},
        {"time_signature": "33/4"},
        {"time_signature": "4/3"},
        {"time_signature": "4/4;anything"},
        {"key_signature": 8},
        {"key_signature": False},
    ],
)
def test_invalid_creation_does_not_generate_or_launch(launcher, kwargs):
    with pytest.raises(ValueError):
        asyncio.run(launcher.create_score(**kwargs))
    assert not launcher.launches
    assert not launcher.runtime.exists()


def test_create_native_score_then_confirm_connection_without_selecting(
    launcher, monkeypatch
):
    converted = []

    async def convert(source, destination, executable):
        converted.append((source, destination, executable))
        destination.write_bytes(b"native score placeholder")

    monkeypatch.setattr(launcher, "_convert_native", convert)
    result = asyncio.run(launcher.create_score("新乐谱", measures=2))
    assert result["success"] and result["created"] and result["ready"]
    path = Path(result["path"])
    assert path.suffix == ".mscz" and path.is_file()
    assert Path(result["source_path"]).is_file()
    assert converted[0][:2] == (path.with_suffix(".musicxml"), path)
    assert launcher.client.ensure_count == 1
    assert launcher.client.selected_instance == "user-editing"
    assert launcher.client.selected_score == "user-document"
    arguments, options = launcher.launches[0]
    assert arguments == [str(launcher.executable), str(path)]
    assert not options.get("shell", False)
    assert options["stdin"] == subprocess.DEVNULL


def test_conversion_failure_retains_source_and_does_not_open_window(
    launcher, monkeypatch
):
    async def convert(source, destination, executable):
        assert source.is_file()
        raise RuntimeError("conversion failed")

    monkeypatch.setattr(launcher, "_convert_native", convert)
    with pytest.raises(RuntimeError, match="conversion failed"):
        asyncio.run(launcher.create_score())
    assert len(list(launcher.runtime.glob("generated/*.musicxml"))) == 1
    assert not launcher.launches


@pytest.mark.parametrize("returncode,output", [(1, b""), (0, None), (0, b"")])
def test_converter_checks_exit_and_nonempty_output(
    launcher, monkeypatch, tmp_path, returncode, output
):
    source, destination = tmp_path / "source.musicxml", tmp_path / "native.mscz"
    source.write_text("<score-partwise/>", encoding="utf-8")
    calls = []

    class Process:
        async def wait(self):
            return returncode

    async def create(*arguments, **kwargs):
        calls.append(arguments)
        if output is not None:
            destination.write_bytes(output)
        return Process()

    monkeypatch.setattr(creation.asyncio, "create_subprocess_exec", create)
    with pytest.raises(RuntimeError, match="conversion failed"):
        asyncio.run(
            launcher._convert_native(source, destination, launcher.executable)
        )
    assert calls == [
        (str(launcher.executable), "-o", str(destination), str(source))
    ]
    assert source.with_suffix(".conversion.log").is_file()
    assert not launcher.launches


def test_converter_timeout_kills_only_its_process_and_never_retries(
    launcher, monkeypatch, tmp_path
):
    source = tmp_path / "source.musicxml"
    source.write_text("<score-partwise/>", encoding="utf-8")
    calls, kills = [], []

    class Process:
        async def wait(self):
            return 0

        def kill(self):
            kills.append(True)

    async def create(*args, **kwargs):
        calls.append(args)
        return Process()

    async def timeout(awaitable, timeout):
        awaitable.close()
        raise asyncio.TimeoutError

    monkeypatch.setattr(creation.asyncio, "create_subprocess_exec", create)
    monkeypatch.setattr(creation.asyncio, "wait_for", timeout)
    with pytest.raises(RuntimeError, match="not retried"):
        asyncio.run(
            launcher._convert_native(
                source, source.with_suffix(".mscz"), launcher.executable
            )
        )
    assert len(calls) == 1 and kills == [True]
    assert source.is_file()


@pytest.mark.parametrize(
    "name",
    ["relative.mscz", "missing.mscz", "unsupported.exe", "directory.mscz"],
)
def test_bad_open_paths_do_not_launch(launcher, tmp_path, name):
    path = tmp_path / name
    if name == "unsupported.exe":
        path.write_bytes(b"x")
    if name == "directory.mscz":
        path.mkdir()
    if name == "relative.mscz":
        path = Path(name)
    with pytest.raises(ValueError):
        asyncio.run(launcher.open_score(path))
    assert not launcher.launches and not launcher.client.ensure_count


def test_existing_same_name_never_associates_new_launch(launcher, tmp_path):
    path = tmp_path / "same.mscz"
    path.write_bytes(b"score")
    launcher.client.instances.append(
        {"instance_id": "preexisting", "scoreId": "old", "name": "same"}
    )
    result = asyncio.run(launcher.open_score(path))
    assert not result["ready"] and result["instance_id"] is None
    assert "more than one" in result["message"]
    assert len(launcher.launches) == 1


def test_ambiguous_new_instances_never_choose_a_target(
    launcher, monkeypatch, tmp_path
):
    path = tmp_path / "same.mscz"
    path.write_bytes(b"score")

    def launch(*args, **kwargs):
        launcher.client.instances.extend(
            [
                {"instance_id": "one", "scoreId": "one-score", "name": "same"},
                {"instance_id": "two", "scoreId": "two-score", "name": "same"},
            ]
        )

    monkeypatch.setattr(creation.subprocess, "Popen", launch)
    result = asyncio.run(launcher.open_score(path))
    assert not result["ready"] and result["instance_id"] is None
    assert "more than one" in result["message"]


def test_parallel_distinct_names_are_associated_without_selection(
    launcher, tmp_path
):
    paths = [tmp_path / "one.mscz", tmp_path / "two.mscz"]
    for path in paths:
        path.write_bytes(b"score")

    async def check():
        return await asyncio.gather(
            *(launcher.open_score(path) for path in paths)
        )

    results = asyncio.run(check())
    assert all(r["ready"] for r in results)
    assert [r["instance_id"] for r in results] == [
        "instance-one.mscz",
        "instance-two.mscz",
    ]
    assert launcher.client.selected_instance == "user-editing"


def test_parallel_same_names_are_flagged_ambiguous(launcher, tmp_path):
    paths = [tmp_path / "one" / "same.mscz", tmp_path / "two" / "same.mscz"]
    for path in paths:
        path.parent.mkdir()
        path.write_bytes(b"score")

    async def check():
        return await asyncio.gather(
            *(launcher.open_score(path) for path in paths)
        )

    results = asyncio.run(check())
    assert all(not r["ready"] and r["instance_id"] is None for r in results)
    assert all("more than one" in r["message"] for r in results)


def test_discovery_failure_before_launch_does_not_launch(
    launcher, monkeypatch, tmp_path
):
    path = tmp_path / "valid.mscz"
    path.write_bytes(b"score")

    async def listing():
        return {"error": "broker unavailable"}

    monkeypatch.setattr(launcher.client, "list_instances", listing)
    with pytest.raises(RuntimeError, match="broker unavailable"):
        asyncio.run(launcher.open_score(path))
    assert not launcher.launches


def test_no_connection_reports_launched_without_relaunch(
    launcher, monkeypatch, tmp_path
):
    path = tmp_path / "valid.mscz"
    path.write_bytes(b"score")
    launcher.connect_timeout = 0.004
    calls = []
    monkeypatch.setattr(
        creation.subprocess, "Popen", lambda *args, **kwargs: calls.append(args)
    )
    result = asyncio.run(launcher.open_score(path))
    assert result["status"] == "launched" and not result["ready"]
    assert "not confirmed" in result["message"]
    assert "Start bridge (启动桥接)" in result["message"]
    assert len(calls) == 1


def test_existing_normalized_absolute_path_is_reused_without_launch(
    launcher, tmp_path
):
    path = tmp_path / "existing.mscz"
    path.write_bytes(b"score")
    alternate_path = str(tmp_path / "subdir" / ".." / "existing.mscz")
    launcher.client.instances.extend(
        [
            {
                "instance_id": "existing",
                "scoreId": "the-score",
                "name": "unrelated display title",
                "path": alternate_path,
            },
            {
                "instance_id": "legacy",
                "scoreId": "legacy-score",
                "name": path.stem,
                "path": None,
            },
        ]
    )
    result = asyncio.run(launcher.open_score(path))
    assert result["ready"] and result["status"] == "already_open"
    assert (
        result["instance_id"] == "existing"
        and result["score_id"] == "the-score"
    )
    assert not launcher.launches
    assert launcher.client.selected_instance == "user-editing"


def test_same_basename_at_different_known_path_does_not_block_new_connection(
    launcher, tmp_path
):
    path = tmp_path / "same.mscz"
    path.write_bytes(b"score")
    launcher.client.instances.append(
        {
            "instance_id": "other",
            "scoreId": "other-score",
            "name": path.stem,
            "path": str(tmp_path / "elsewhere" / path.name),
        }
    )
    result = asyncio.run(launcher.open_score(path))
    assert result["ready"] and result["instance_id"] == "instance-same.mscz"
    assert len(launcher.launches) == 1


def test_new_exact_path_takes_priority_over_preexisting_unknown_name(
    launcher, monkeypatch, tmp_path
):
    path = tmp_path / "same.mscz"
    path.write_bytes(b"score")
    launcher.client.instances.append(
        {"instance_id": "legacy", "scoreId": "legacy-score", "name": path.stem}
    )

    def launch(*args, **kwargs):
        launcher.client.instances.append(
            {
                "instance_id": "exact",
                "scoreId": "exact-score",
                "name": path.stem,
                "path": str(path),
            }
        )

    monkeypatch.setattr(creation.subprocess, "Popen", launch)
    result = asyncio.run(launcher.open_score(path))
    assert result["ready"] and result["instance_id"] == "exact"


def test_known_different_path_is_never_selected_by_matching_name(
    launcher, monkeypatch, tmp_path
):
    path = tmp_path / "same.mscz"
    path.write_bytes(b"score")
    launcher.connect_timeout = 0.005

    def launch(*args, **kwargs):
        launcher.client.instances.append(
            {
                "instance_id": "wrong",
                "scoreId": "wrong-score",
                "name": path.stem,
                "path": str(tmp_path / "other" / path.name),
            }
        )

    monkeypatch.setattr(creation.subprocess, "Popen", launch)
    result = asyncio.run(launcher.open_score(path))
    assert not result["ready"] and result["instance_id"] is None
    assert "not confirmed" in result["message"]


def test_parallel_same_basename_with_distinct_absolute_paths_is_unambiguous(
    launcher, monkeypatch, tmp_path
):
    paths = [tmp_path / "one" / "same.mscz", tmp_path / "two" / "same.mscz"]
    for path in paths:
        path.parent.mkdir()
        path.write_bytes(b"score")

    def launch(arguments, **kwargs):
        path = Path(arguments[1])
        launcher.client.instances.append(
            {
                "instance_id": path.parent.name,
                "scoreId": "score-" + path.parent.name,
                "name": path.stem,
                "path": str(path),
            }
        )

    monkeypatch.setattr(creation.subprocess, "Popen", launch)

    async def check():
        return await asyncio.gather(
            *(launcher.open_score(path) for path in paths)
        )

    results = asyncio.run(check())
    assert all(result["ready"] for result in results)
    assert [result["instance_id"] for result in results] == ["one", "two"]
    assert launcher.client.selected_instance == "user-editing"


def test_duplicate_existing_exact_paths_do_not_choose_or_launch(
    launcher, tmp_path
):
    path = tmp_path / "duplicate.mscz"
    path.write_bytes(b"score")
    launcher.client.instances.extend(
        [
            {
                "instance_id": "one",
                "scoreId": "one-score",
                "name": path.stem,
                "path": str(path),
            },
            {
                "instance_id": "two",
                "scoreId": "two-score",
                "name": path.stem,
                "path": str(path),
            },
        ]
    )
    result = asyncio.run(launcher.open_score(path))
    assert not result["ready"] and result["instance_id"] is None
    assert result["status"] == "already_open"
    assert not launcher.launches


@pytest.mark.skipif(os.name != "nt", reason="Windows standard install fallback")
@pytest.mark.parametrize("system_drive", [None, "D:"])
def test_executable_discovery_with_sanitized_stdio_environment(
    launcher, monkeypatch, system_drive
):
    launcher.executable = None
    for variable in (
        "MUSESCORE_EXECUTABLE",
        "ProgramFiles",
        "ProgramFiles(x86)",
        "SystemDrive",
    ):
        monkeypatch.delenv(variable, raising=False)
    if system_drive:
        monkeypatch.setenv("SystemDrive", system_drive)
    expected = Path(
        (system_drive or "C:") + "/Program Files/MuseScore 4/bin/MuseScore4.exe"
    )
    monkeypatch.setattr(Path, "is_file", lambda path: path == expected)
    monkeypatch.setattr(creation.shutil, "which", lambda command: None)
    assert launcher._find_executable() == expected


def test_explicit_executable_environment_takes_priority(launcher, monkeypatch):
    expected = Path(launcher.executable)
    launcher.executable = None
    monkeypatch.setenv("MUSESCORE_EXECUTABLE", str(expected))
    assert launcher._find_executable() == expected


def test_create_at_explicit_unicode_path_publishes_native_file(
    launcher, monkeypatch, tmp_path
):
    destination = tmp_path / "新乐谱 🎵.mscz"
    native_bytes = b"complete native score"
    conversions = []

    async def convert(source, staged, executable):
        conversions.append((source, staged))
        assert staged.parent.parent == destination.parent
        assert not destination.exists()
        assert ET.parse(source).findtext("work/work-title") == "二重奏"
        staged.write_bytes(native_bytes)

    monkeypatch.setattr(launcher, "_convert_native", convert)
    result = asyncio.run(
        launcher.create_score(
            "二重奏", instruments=["violin", "cello"], path=destination
        )
    )
    assert result["ready"] and result["created"]
    assert Path(result["path"]) == destination
    assert destination.read_bytes() == native_bytes
    assert len(conversions) == 1
    assert not list(tmp_path.glob(".musescore-mcp-*"))
    assert launcher.launches[0][0][1] == str(destination)


@pytest.mark.parametrize(
    "kind",
    [
        "relative",
        "wrong_extension",
        "missing_parent",
        "existing_file",
        "existing_directory",
    ],
)
def test_invalid_creation_destination_causes_no_mutation(
    launcher, tmp_path, kind
):
    destination = tmp_path / "score.mscz"
    if kind == "relative":
        destination = Path("relative.mscz")
    elif kind == "wrong_extension":
        destination = tmp_path / "score.musicxml"
    elif kind == "missing_parent":
        destination = tmp_path / "missing" / "score.mscz"
    elif kind == "existing_file":
        destination.write_bytes(b"user's existing score")
    elif kind == "existing_directory":
        destination.mkdir()
    with pytest.raises(ValueError):
        asyncio.run(launcher.create_score(path=destination))
    assert not launcher.runtime.exists()
    assert not launcher.launches
    assert not list(tmp_path.glob(".musescore-mcp-*"))
    if kind == "existing_file":
        assert destination.read_bytes() == b"user's existing score"


def test_destination_created_during_conversion_is_never_overwritten(
    launcher, monkeypatch, tmp_path
):
    destination = tmp_path / "raced.mscz"
    actual_link = creation.os.link

    async def convert(source, staged, executable):
        staged.write_bytes(b"our complete new score")

    def competing_link(source, target):
        Path(target).write_bytes(b"other writer's score")
        return actual_link(source, target)

    monkeypatch.setattr(launcher, "_convert_native", convert)
    monkeypatch.setattr(creation.os, "link", competing_link)
    with pytest.raises(RuntimeError, match="was not overwritten"):
        asyncio.run(launcher.create_score(path=destination))
    assert destination.read_bytes() == b"other writer's score"
    assert not launcher.launches
    assert not list(tmp_path.glob(".musescore-mcp-*"))
    assert len(list(launcher.runtime.glob("generated/*.musicxml"))) == 1


def test_failed_explicit_conversion_cleans_staging_and_keeps_diagnostics(
    launcher, monkeypatch, tmp_path
):
    destination = tmp_path / "failed.mscz"

    async def convert(source, staged, executable):
        staged.write_bytes(b"partial output")
        source.with_suffix(".conversion.log").write_text(
            "conversion diagnostic", encoding="utf-8"
        )
        raise RuntimeError("conversion failed")

    monkeypatch.setattr(launcher, "_convert_native", convert)
    with pytest.raises(RuntimeError, match="conversion failed"):
        asyncio.run(launcher.create_score(path=destination))
    assert not destination.exists()
    assert not launcher.launches
    assert not list(tmp_path.glob(".musescore-mcp-*"))
    assert len(list(launcher.runtime.glob("generated/*.musicxml"))) == 1
    assert len(list(launcher.runtime.glob("generated/*.conversion.log"))) == 1


@pytest.mark.parametrize("return_code", [0, 2])
def test_windows_launch_uses_local_wmi_without_shell_or_killable_fallback(
    launcher, monkeypatch, tmp_path, return_code
):
    if os.name != "nt":
        pytest.skip("Windows independent document launch")
    import pythoncom
    import win32com.client

    lifecycle, calls = [], []
    startup, parameters = SimpleNamespace(), SimpleNamespace()
    process_class = SimpleNamespace(
        Methods_=lambda name: SimpleNamespace(
            InParameters=SimpleNamespace(SpawnInstance_=lambda: parameters)
        ),
        ExecMethod_=lambda name, args: (
            calls.append((name, args))
            or SimpleNamespace(ReturnValue=return_code, ProcessId=12345)
        ),
    )
    service = SimpleNamespace(
        Get=lambda name: (
            SimpleNamespace(SpawnInstance_=lambda: startup)
            if name == "Win32_ProcessStartup"
            else process_class
        )
    )

    def get_object(moniker):
        assert (
            moniker
            == r"winmgmts:{impersonationLevel=impersonate}!\\.\root\cimv2"
        )
        return service

    monkeypatch.setattr(win32com.client, "GetObject", get_object)
    monkeypatch.setattr(
        pythoncom, "CoInitialize", lambda: lifecycle.append("init")
    )
    monkeypatch.setattr(
        pythoncom, "CoUninitialize", lambda: lifecycle.append("uninit")
    )
    path = tmp_path / "乐谱 & title.mscz"
    if return_code:
        with pytest.raises(RuntimeError, match="WMI code 2"):
            creation._launch_windows_application(launcher.executable, path)
    else:
        assert (
            creation._launch_windows_application(launcher.executable, path)
            == 12345
        )
    assert lifecycle == ["init", "uninit"]
    assert startup.CreateFlags == subprocess.CREATE_BREAKAWAY_FROM_JOB
    assert startup.ShowWindow == 1
    assert parameters.CommandLine == subprocess.list2cmdline(
        [str(launcher.executable), str(path)]
    )
    assert parameters.CurrentDirectory == str(tmp_path)
    assert parameters.ProcessStartupInformation is startup
    assert calls == [("Create", parameters)]
    assert not launcher.launches


def test_created_file_path_is_returned_when_document_launch_fails(
    launcher, monkeypatch
):
    async def convert(source, native, executable):
        native.write_bytes(b"complete native score")

    async def fail_open(path, executable):
        raise RuntimeError("WMI is unavailable")

    monkeypatch.setattr(launcher, "_convert_native", convert)
    monkeypatch.setattr(launcher, "_open", fail_open)
    result = asyncio.run(launcher.create_score())
    assert not result["success"] and result["created"] and not result["ready"]
    assert result["status"] == "created" and result["instance_id"] is None
    assert Path(result["path"]).read_bytes() == b"complete native score"
    assert Path(result["source_path"]).is_file()
    assert "WMI is unavailable" in result["error"]
    assert "do not create it again" in result["message"]
