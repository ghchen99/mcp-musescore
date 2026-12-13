"""File publication tests use real disk writes and a deterministic plugin stub."""

import asyncio
import hashlib
from pathlib import Path
from typing import Any, Callable, cast

import pytest

from src.files.saving import ScoreFiles


def run(coro):
    return asyncio.run(coro)


class Plugin:
    def __init__(self, path=None):
        self.selected_instance = "a"
        self.selected_score = "score-a"
        self.instances = [
            {"instance_id": "a", "scoreId": "score-a"},
            {"instance_id": "b", "scoreId": "score-b"},
        ]
        self.path = path
        self.calls = []
        self.write: Callable[[Path], object] = lambda path: path.write_bytes(
            b"generated score"
        )
        self.write_result: dict[str, Any] = {
            "status": "success",
            "result": {"success": True},
        }
        self.save = lambda: None
        self.save_result: dict[str, Any] = {
            "status": "success",
            "result": {"success": True},
        }
        self.info_hook = lambda: None
        self.score_id = None
        self.modified = False

    async def list_instances(self):
        return {"instances": self.instances}

    async def send_command(self, action, params=None, *, instance_id=None):
        assert instance_id is not None
        self.calls.append((action, params, instance_id))
        if action == "getFileInfo":
            self.info_hook()
            return {
                "status": "success",
                "result": {
                    "scoreId": self.score_id or "score-" + instance_id,
                    "path": str(self.path) if self.path else None,
                    "native": bool(
                        self.path
                        and self.path.suffix.lower() in {".mscz", ".mscx"}
                    ),
                    "modified": self.modified,
                },
            }
        if action == "writeScoreFile":
            assert params is not None
            self.write(Path(params["path"]))
            return self.with_identity(
                self.write_result, params["path"], instance_id
            )
        if action == "saveCurrentScore":
            self.save()
            return self.with_identity(
                self.save_result, str(self.path), instance_id
            )
        raise AssertionError(action)

    @staticmethod
    def with_identity(response, path, instance_id):
        if response.get("status") == "success" and isinstance(
            response.get("result"), dict
        ):
            return {
                **response,
                "result": {
                    "path": path,
                    "scoreId": "score-" + instance_id,
                    **response["result"],
                },
            }
        return response


def test_unicode_copy_keeps_selection_and_pins_document(tmp_path):
    source = tmp_path / "原稿.mscz"
    source.write_bytes(b"saved native score including layout")
    plugin = Plugin(source)
    destination = tmp_path / "新乐谱 钢琴.mscz"
    plugin.info_hook = lambda: setattr(plugin, "selected_instance", "b")
    result = run(ScoreFiles(plugin).save_score_copy(str(destination)))
    assert result["success"] and result["operation"] == "save_copy"
    assert result["document_path_changed"] is False
    assert result["copied_saved_file"] is True
    assert result["sha256"] == hashlib.sha256(source.read_bytes()).hexdigest()
    assert destination.read_bytes() == source.read_bytes()
    action, params, target = plugin.calls[-1]
    assert action == "getFileInfo" and target == "a"
    assert [call[0] for call in plugin.calls] == ["getFileInfo", "getFileInfo"]
    assert plugin.selected_instance == "b"
    assert set(tmp_path.iterdir()) == {source, destination}


@pytest.mark.parametrize("modified", [True, None])
def test_copy_refuses_dirty_or_unavailable_state(tmp_path, modified):
    source = tmp_path / "score.mscz"
    source.write_bytes(b"saved native score")
    plugin = Plugin(source)
    plugin.modified = modified
    result = run(
        ScoreFiles(plugin).save_score_copy(str(tmp_path / "copy.mscz"))
    )
    assert "save_score first" in result["error"]
    assert [call[0] for call in plugin.calls] == ["getFileInfo"]
    assert list(tmp_path.iterdir()) == [source]


def test_copy_refuses_format_conversion_and_current_document(tmp_path):
    source = tmp_path / "score.mscz"
    source.write_bytes(b"saved native score")
    plugin = Plugin(source)
    files = ScoreFiles(plugin)
    assert (
        "Supported file extensions: .mscz"
        in run(files.save_score_copy(str(tmp_path / "copy.mscx")))["error"]
    )
    assert (
        "must differ"
        in run(files.save_score_copy(str(source), overwrite=True))["error"]
    )
    assert all(call[0] == "getFileInfo" for call in plugin.calls)
    assert source.read_bytes() == b"saved native score"


def test_copy_refuses_mscx_source_with_external_resources(tmp_path):
    source = tmp_path / "score.mscx"
    source.write_bytes(b"score depending on external resources")
    plugin = Plugin(source)
    result = run(
        ScoreFiles(plugin).save_score_copy(str(tmp_path / "copy.mscz"))
    )
    assert "external resources" in result["error"]
    assert list(tmp_path.iterdir()) == [source]
    assert [call[0] for call in plugin.calls] == ["getFileInfo"]


@pytest.mark.parametrize("change", ["dirty", "document", "path", "disk"])
def test_copy_rechecks_saved_document_before_publishing(tmp_path, change):
    source = tmp_path / "score.mscz"
    source.write_bytes(b"saved native score")
    destination = tmp_path / "copy.mscz"
    destination.write_bytes(b"original destination")
    plugin = Plugin(source)

    def update_second_info():
        if len(plugin.calls) == 2:
            if change == "dirty":
                plugin.modified = True
            elif change == "document":
                plugin.score_id = "replacement-score"
            elif change == "path":
                plugin.path = tmp_path / "different.mscz"
            elif change == "disk":
                source.write_bytes(b"different saved native file")

    plugin.info_hook = update_second_info
    result = run(
        ScoreFiles(plugin).save_score_copy(str(destination), overwrite=True)
    )
    assert "error" in result
    assert destination.read_bytes() == b"original destination"
    assert set(tmp_path.iterdir()) == {source, destination}


def test_copy_protects_no_overwrite_race(tmp_path):
    source = tmp_path / "score.mscz"
    source.write_bytes(b"saved native score")
    destination = tmp_path / "copy.mscz"
    plugin = Plugin(source)

    def update_second_info():
        if len(plugin.calls) == 2:
            destination.write_bytes(b"another writer")

    plugin.info_hook = update_second_info
    result = run(ScoreFiles(plugin).save_score_copy(str(destination)))
    assert "not overwritten" in result["error"]
    assert destination.read_bytes() == b"another writer"
    assert set(tmp_path.iterdir()) == {source, destination}


def test_failed_export_never_replaces_and_cleans_staging(tmp_path):
    plugin = Plugin()
    destination = tmp_path / "score.pdf"
    destination.write_bytes(b"original")
    plugin.write_result = {"status": "error", "message": "writeScore failed"}
    result = run(
        ScoreFiles(plugin).export_score(str(destination), overwrite=True)
    )
    assert result == plugin.write_result
    assert destination.read_bytes() == b"original"
    assert list(tmp_path.iterdir()) == [destination]


def test_false_write_result_is_a_failure_even_if_staging_file_exists(tmp_path):
    plugin = Plugin()
    plugin.write_result = {"status": "success", "result": False}
    result = run(ScoreFiles(plugin).export_score(str(tmp_path / "score.pdf")))
    assert not result["success"]
    assert list(tmp_path.iterdir()) == []


def test_no_overwrite_race_preserves_other_writer(tmp_path):
    plugin = Plugin()
    destination = tmp_path / "score.musicxml"

    def write(staging):
        staging.write_bytes(b"our export")
        destination.write_bytes(b"concurrent writer")

    plugin.write = write
    result = run(ScoreFiles(plugin).export_score(str(destination)))
    assert not result["success"]
    assert destination.read_bytes() == b"concurrent writer"
    assert list(tmp_path.iterdir()) == [destination]


@pytest.mark.parametrize("output", ["absent", "empty", "wrong_filename"])
def test_success_response_without_exact_output_never_replaces(tmp_path, output):
    plugin = Plugin()
    destination = tmp_path / "score.mxl"
    destination.write_bytes(b"original")

    def write(staging):
        if output == "empty":
            staging.touch()
        elif output == "wrong_filename":
            staging.with_name("score-1.mxl").write_bytes(b"wrong file")

    plugin.write = write
    result = run(
        ScoreFiles(plugin).export_score(str(destination), overwrite=True)
    )
    assert "error" in result
    assert destination.read_bytes() == b"original"
    assert list(tmp_path.iterdir()) == [destination]


def test_explicit_target_export_and_overwrite(tmp_path):
    plugin = Plugin()
    destination = tmp_path / "score.mid"
    destination.write_bytes(b"original")
    result = run(
        ScoreFiles(plugin).export_score(
            str(destination), overwrite=True, instance_id="b"
        )
    )
    assert result["success"] and result["bytes"] == len(b"generated score")
    assert plugin.calls[-1][2] == "b"
    assert plugin.calls[-1][1]["expectedScoreId"] == "score-b"
    assert plugin.selected_instance == "a"


@pytest.mark.parametrize("name", ["score.png", "score.mscz", "score.txt"])
def test_export_rejects_unsupported_extension_without_contacting_plugin(
    tmp_path, name
):
    plugin = Plugin()
    assert "error" in run(ScoreFiles(plugin).export_score(str(tmp_path / name)))
    assert plugin.calls == []


def test_rejects_existing_files_directories_relative_urls_and_nonboolean(
    tmp_path,
):
    plugin = Plugin()
    files = ScoreFiles(plugin)
    occupied = tmp_path / "score.pdf"
    occupied.write_bytes(b"original")
    directory = tmp_path / "folder.pdf"
    directory.mkdir()
    for path in [
        str(occupied),
        str(directory),
        "relative.pdf",
        "https://example.com/score.pdf",
        "//server/share/file.pdf",
    ]:
        assert "error" in run(files.export_score(path))
    assert "error" in run(
        files.export_score(
            str(tmp_path / "other.pdf"), overwrite=cast(Any, "true")
        )
    )
    assert plugin.calls == []


def test_destination_symlink_is_rejected_even_with_overwrite(tmp_path):
    target = tmp_path / "original.pdf"
    target.write_bytes(b"original")
    link = tmp_path / "link.pdf"
    try:
        link.symlink_to(target)
    except OSError:
        pytest.skip(
            "Creating symlinks requires an OS privilege unavailable to this test process"
        )
    plugin = Plugin()
    result = run(ScoreFiles(plugin).export_score(str(link), overwrite=True))
    assert "error" in result
    assert plugin.calls == []
    assert link.is_symlink() and target.read_bytes() == b"original"


def test_changed_document_during_info_never_writes(tmp_path):
    plugin = Plugin()
    plugin.score_id = "replacement"
    result = run(
        ScoreFiles(plugin).save_score_copy(str(tmp_path / "score.mscz"))
    )
    assert "changed documents" in result["error"]
    assert [call[0] for call in plugin.calls] == ["getFileInfo"]
    assert list(tmp_path.iterdir()) == []


def test_stale_selection_and_disconnected_target_never_get_info(tmp_path):
    plugin = Plugin()
    plugin.selected_score = "old-document"
    files = ScoreFiles(plugin)
    assert (
        "changed documents"
        in run(files.export_score(str(tmp_path / "score.pdf")))["error"]
    )
    assert (
        "disconnected"
        in run(
            files.export_score(
                str(tmp_path / "score.pdf"), instance_id="missing"
            )
        )["error"]
    )
    assert plugin.calls == []


@pytest.mark.parametrize("native", [False, True])
def test_unsaved_imported_or_missing_file_does_not_dispatch_save(
    tmp_path, native
):
    path = tmp_path / ("missing.mscz" if native else "import.musicxml")
    plugin = Plugin(path)
    result = run(ScoreFiles(plugin).save_score())
    assert "error" in result
    assert [call[0] for call in plugin.calls] == ["getFileInfo"]


def test_native_save_verifies_disk_and_expected_path(tmp_path):
    path = tmp_path / "原稿.mscz"
    path.write_bytes(b"old")
    plugin = Plugin(path)
    plugin.save = lambda: path.write_bytes(b"new native score")
    result = run(ScoreFiles(plugin).save_score())
    assert result["success"] and result["operation"] == "save"
    assert result["bytes"] == len(b"new native score")
    assert plugin.calls[-1] == (
        "saveCurrentScore",
        {
            "expectedPath": str(path),
            "expectedScoreId": "score-a",
        },
        "a",
    )


def test_unchanged_native_save_is_unconfirmed_and_never_retried(tmp_path):
    path = tmp_path / "score.mscx"
    path.write_bytes(b"score")
    plugin = Plugin(path)
    files = ScoreFiles(plugin)
    files.save_timeout = 0.01
    result = run(files.save_score())
    assert not result["success"] and result["status"] == "unconfirmed"
    assert [call[0] for call in plugin.calls].count("saveCurrentScore") == 1


def test_clean_document_confirms_unchanged_save(tmp_path):
    path = tmp_path / "score.mscz"
    path.write_bytes(b"score")
    plugin = Plugin(path)
    plugin.save_result["result"]["modified"] = False
    assert run(ScoreFiles(plugin).save_score())["success"]


@pytest.mark.parametrize(
    "field,value",
    [
        ("scoreId", "wrong-score"),
        ("scoreId", None),
        ("path", "wrong-path.mscz"),
        ("path", None),
    ],
)
def test_native_save_never_confirms_mismatched_response_even_after_disk_write(
    tmp_path, field, value
):
    path = tmp_path / "score.mscz"
    path.write_bytes(b"old")
    plugin = Plugin(path)
    plugin.save = lambda: path.write_bytes(b"new native score")
    plugin.save_result["result"].update({field: value, "modified": False})
    result = run(ScoreFiles(plugin).save_score())
    assert not result["success"] and result["status"] == "unconfirmed"
    assert "expected document and path" in result["message"]
    assert [call[0] for call in plugin.calls].count("saveCurrentScore") == 1


@pytest.mark.parametrize(
    "field,value",
    [
        ("scoreId", "wrong-score"),
        ("scoreId", None),
        ("path", "wrong-path.pdf"),
        ("path", None),
    ],
)
def test_export_rejects_mismatched_response_without_replacing_destination(
    tmp_path, field, value
):
    destination = tmp_path / "score.pdf"
    destination.write_bytes(b"original")
    plugin = Plugin()
    plugin.write_result["result"][field] = value
    result = run(
        ScoreFiles(plugin).export_score(str(destination), overwrite=True)
    )
    assert not result["success"] and "expected document" in result["error"]
    assert destination.read_bytes() == b"original"
    assert list(tmp_path.iterdir()) == [destination]


def test_stale_plugin_error_passes_through_without_publishing(tmp_path):
    plugin = Plugin()
    plugin.write_result = {
        "status": "error",
        "code": "score_changed",
        "message": "Score changed",
    }
    result = run(ScoreFiles(plugin).export_score(str(tmp_path / "score.pdf")))
    assert result == plugin.write_result
    assert list(tmp_path.iterdir()) == []
