"""Save the selected document and publish exports without risking existing files."""

import asyncio
import hashlib
import os
import tempfile
from pathlib import Path

from ..client.protocols import FileClient

NATIVE_FORMATS = frozenset({".mscz", ".mscx"})
COPY_FORMATS = frozenset({".mscz"})
EXPORT_FORMATS = frozenset({".musicxml", ".mxl", ".pdf", ".mid"})


def _error(message: str) -> dict:
    return {"success": False, "error": message}


def _payload(response: dict) -> dict | None:
    if not isinstance(response, dict) or response.get("status") != "success":
        return None
    return response.get("result")


def _failure(response: dict, message: str) -> dict:
    if isinstance(response, dict) and (
        "error" in response or response.get("status") == "error"
    ):
        return response
    return _error(message)


def _path(value: object, extensions: frozenset[str]) -> Path:
    if not isinstance(value, str) or not value.strip() or "\x00" in value:
        raise ValueError("path must be a nonempty absolute local file path.")
    if "://" in value or value.startswith(("\\\\", "//")):
        raise ValueError(
            "URLs, network paths, and device paths are not supported."
        )
    path = Path(value)
    if not path.is_absolute():
        raise ValueError(
            "path must be absolute; environment variables and ~ are not expanded."
        )
    if path.suffix.lower() not in extensions:
        raise ValueError(
            "Supported file extensions: " + ", ".join(sorted(extensions))
        )
    if os.name == "nt" and ":" in str(path)[len(path.drive) :]:
        raise ValueError("Alternate data streams are not supported.")
    if not path.parent.is_dir():
        raise ValueError("The destination parent directory must already exist.")
    if path.is_symlink() or (path.exists() and not path.is_file()):
        raise ValueError(
            "The destination must be a regular file, not a directory or symlink."
        )
    return path


def _stamp(path: Path) -> tuple[int, int] | None:
    try:
        stat = path.stat()
        return stat.st_mtime_ns, stat.st_size
    except OSError:
        return None


def _identity(stat: os.stat_result) -> tuple:
    return stat.st_dev, stat.st_ino, stat.st_mtime_ns, stat.st_size


def _publish(
    staging: Path,
    destination: Path,
    overwrite: bool,
    extensions: frozenset[str],
) -> None:
    # Recheck the type, then publish atomically. A hard link refuses a file
    # appearing after validation without any clobbering rename window.
    _path(str(destination), extensions)
    if overwrite:
        os.replace(staging, destination)
    else:
        os.link(staging, destination)
        staging.unlink()


class ScoreFiles:
    """Keep instance/document identity fixed through each file operation."""

    def __init__(self, client: FileClient) -> None:
        """Use the supplied broker client for document checks and writes."""
        self.client = client
        self.save_timeout = 2.0

    @staticmethod
    def _is_native(info: dict) -> bool:
        """Accept the current plugin key and the legacy test/client key."""
        return info.get("isNative") is True or info.get("native") is True

    async def _info(self, instance_id: str | None) -> tuple:
        if instance_id is not None and (
            not isinstance(instance_id, str) or not instance_id
        ):
            return None, None, _error("instance_id must be a nonempty string.")
        selected = getattr(self.client, "selected_instance", None)
        selected_score = getattr(self.client, "selected_score", None)
        listing = await self.client.list_instances()
        if "error" in listing:
            return None, None, listing
        instances = listing.get("instances", [])
        target_id = instance_id if instance_id is not None else selected
        if target_id is None:
            if len(instances) != 1:
                return (
                    None,
                    None,
                    _error(
                        "Select a score using list_musescore_instances and select_musescore_instance."
                    ),
                )
            target_id = instances[0]["instance_id"]
        target = next(
            (item for item in instances if item["instance_id"] == target_id),
            None,
        )
        if target is None:
            return (
                None,
                None,
                _error(
                    "The MuseScore instance disconnected. Select a target again."
                ),
            )
        if (
            instance_id is None
            and selected is not None
            and selected_score != target.get("scoreId")
        ):
            return (
                None,
                None,
                _error(
                    "The selected instance changed documents. Select the intended score again."
                ),
            )
        expected_score = target.get("scoreId")
        if not expected_score:
            return (
                None,
                None,
                _error("The MuseScore instance has no identified open score."),
            )
        response = await self.client.send_command(
            "getFileInfo", instance_id=target_id
        )
        info = _payload(response)
        if not isinstance(info, dict):
            return (
                None,
                None,
                _failure(
                    response, "MuseScore did not return valid file information."
                ),
            )
        if info.get("scoreId") != expected_score:
            return (
                None,
                None,
                _error(
                    "The instance changed documents while reading file information. Select it again."
                ),
            )
        return target_id, info, None

    async def save_score(self, instance_id: str | None = None) -> dict:
        """Run MuseScore's native Save for an existing native document only."""
        target, info, error = await self._info(instance_id)
        if error is not None:
            return error
        if not self._is_native(info) or not info.get("path"):
            return _error(
                "This score has no existing native .mscz/.mscx path. First save it in MuseScore, or export_score to MusicXML."
            )
        try:
            path = _path(info["path"], NATIVE_FORMATS)
            before = _stamp(path)
            if before is None or before[1] <= 0:
                return _error(
                    "The current native score file must exist and be nonempty before saving."
                )
            response = await self.client.send_command(
                "saveCurrentScore",
                {
                    "expectedPath": info["path"],
                    "expectedScoreId": info["scoreId"],
                },
                instance_id=target,
            )
            result = _payload(response)
            if (
                not isinstance(result, dict)
                or result.get("success") is not True
            ):
                return _failure(
                    response,
                    "MuseScore did not confirm Save; the command was not retried.",
                )
            if (
                result.get("scoreId") != info["scoreId"]
                or result.get("path") != info["path"]
            ):
                return {
                    "success": False,
                    "status": "unconfirmed",
                    "operation": "save",
                    "path": str(path),
                    "scoreId": info["scoreId"],
                    "message": "MuseScore's Save response did not identify the expected document and path. The outcome is unconfirmed; the command was not retried.",
                }
            deadline = asyncio.get_running_loop().time() + self.save_timeout
            while True:
                after = _stamp(path)
                if (
                    after is not None
                    and after[1] > 0
                    and (
                        after != before
                        or result.get("modified") is False
                        or result.get("already_saved") is True
                    )
                ):
                    return {
                        "success": True,
                        "operation": "save",
                        "path": str(path),
                        "bytes": after[1],
                        "scoreId": info["scoreId"],
                        "document_path_changed": False,
                    }
                if asyncio.get_running_loop().time() >= deadline:
                    return {
                        "success": False,
                        "status": "unconfirmed",
                        "operation": "save",
                        "path": str(path),
                        "scoreId": info["scoreId"],
                        "message": "MuseScore accepted Save, but disk changes could not be confirmed. The command was not retried.",
                    }
                await asyncio.sleep(0.05)
        except (OSError, ValueError) as exc:
            return _error(str(exc))

    async def save_score_copy(
        self, path: str, overwrite: bool = False, instance_id: str | None = None
    ) -> dict:
        """Copy a verified clean MSCZ snapshot, which includes embedded resources."""
        if not isinstance(overwrite, bool):
            return _error("overwrite must be a boolean.")
        try:
            destination = _path(path, COPY_FORMATS)
            if destination.exists() and not overwrite:
                return _error(
                    "The destination already exists. Set overwrite=true only to replace it intentionally."
                )
            target, info, error = await self._info(instance_id)
            if error is not None:
                return error
            if not self._is_native(info) or not info.get("path"):
                return _error(
                    "A native copy requires an existing saved .mscz document. Save it as MSCZ in MuseScore first, or export_score to MusicXML."
                )
            if info.get("modified") is not False:
                return _error(
                    "The document has unsaved changes or its saved state is unavailable. Call save_score first, then save_score_copy."
                )
            source = _path(info["path"], NATIVE_FORMATS)
            if source.suffix.lower() != ".mscz":
                return _error(
                    "Native copying supports .mscz only. An MSCX document can depend on external resources; save it as MSCZ in MuseScore first."
                )
            if not source.is_file() or source.stat().st_size <= 0:
                return _error(
                    "The current native score file must exist and be nonempty before copying."
                )
            if source.resolve() == destination.resolve() or (
                destination.exists() and source.samefile(destination)
            ):
                return _error(
                    "The copy destination must differ from the current score file. Use save_score to save that document."
                )
            with tempfile.TemporaryDirectory(
                prefix=".musescore-mcp-", dir=destination.parent
            ) as temporary:
                staging = Path(temporary) / (
                    "score" + destination.suffix.lower()
                )
                digest = hashlib.sha256()
                with source.open("rb") as reader, staging.open("wb") as writer:
                    before = _identity(os.fstat(reader.fileno()))
                    while block := reader.read(1024 * 1024):
                        writer.write(block)
                        digest.update(block)
                    after = _identity(os.fstat(reader.fileno()))
                if before[3] <= 0 or staging.stat().st_size != before[3]:
                    return _error(
                        "The saved source file became empty or incomplete while copying. The destination was not changed."
                    )
                if before != after or before != _identity(source.stat()):
                    return _error(
                        "The saved source file changed while it was copied. The destination was not changed."
                    )
                # The native file exporter in MuseScore 4.7.5 fails through the
                # plugin API. Preserve every byte of a verified saved snapshot.
                _, refreshed, error = await self._info(target)
                if error is not None:
                    return error
                if (
                    refreshed.get("scoreId") != info["scoreId"]
                    or refreshed.get("path") != info["path"]
                    or not self._is_native(refreshed)
                    or refreshed.get("modified") is not False
                ):
                    return _error(
                        "The document, path, or saved state changed while copying. Save the intended document and try again."
                    )
                if before != _identity(source.stat()):
                    return _error(
                        "The saved source file changed while its document was checked. The destination was not changed."
                    )
                _publish(staging, destination, overwrite, COPY_FORMATS)
                return {
                    "success": True,
                    "operation": "save_copy",
                    "path": str(destination),
                    "source_path": str(source),
                    "bytes": before[3],
                    "sha256": digest.hexdigest(),
                    "scoreId": info["scoreId"],
                    "copied_saved_file": True,
                    "document_path_changed": False,
                }
        except FileExistsError:
            return _error(
                "The destination appeared before copying finished and was not overwritten."
            )
        except (OSError, ValueError) as exc:
            return _error(str(exc))

    async def export_score(
        self, path: str, overwrite: bool = False, instance_id: str | None = None
    ) -> dict:
        """Export one MusicXML, compressed MusicXML, PDF, or MIDI file."""
        return await self._write(
            path, overwrite, instance_id, EXPORT_FORMATS, "export"
        )

    async def _write(
        self,
        value: object,
        overwrite: bool,
        instance_id: str | None,
        extensions: frozenset[str],
        operation: str,
    ) -> dict:
        if not isinstance(overwrite, bool):
            return _error("overwrite must be a boolean.")
        try:
            destination = _path(value, extensions)
            if destination.exists() and not overwrite:
                return _error(
                    "The destination already exists. Set overwrite=true only to replace it intentionally."
                )
            target, info, error = await self._info(instance_id)
            if error is not None:
                return error
            with tempfile.TemporaryDirectory(
                prefix=".musescore-mcp-", dir=destination.parent
            ) as temporary:
                staging = Path(temporary) / (
                    "score" + destination.suffix.lower()
                )
                response = await self.client.send_command(
                    "writeScoreFile",
                    {
                        "path": str(staging),
                        "format": destination.suffix.lower()[1:],
                        "expectedScoreId": info["scoreId"],
                    },
                    instance_id=target,
                )
                result = _payload(response)
                if (
                    not isinstance(result, dict)
                    or result.get("success") is not True
                ):
                    return _failure(
                        response,
                        "MuseScore reported an unsuccessful write; the destination was not changed.",
                    )
                if result.get("scoreId") != info["scoreId"] or result.get(
                    "path"
                ) != str(staging):
                    return _error(
                        "MuseScore's export response did not identify the expected document and output path; the destination was not changed."
                    )
                if (
                    staging.is_symlink()
                    or not staging.is_file()
                    or staging.stat().st_size <= 0
                ):
                    return _error(
                        "MuseScore did not produce the expected nonempty output file; the destination was not changed."
                    )
                size = staging.stat().st_size
                _publish(staging, destination, overwrite, extensions)
                return {
                    "success": True,
                    "operation": operation,
                    "path": str(destination),
                    "bytes": size,
                    "scoreId": info["scoreId"],
                    "document_path_changed": False,
                }
        except FileExistsError:
            return _error(
                "The destination appeared before export finished and was not overwritten."
            )
        except (OSError, ValueError) as exc:
            return _error(str(exc))
