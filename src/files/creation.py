"""Create blank MusicXML scores and open score files in MuseScore.

Launching a document and discovering its bridge connection are separate
outcomes. Native scores are associated by their source paths. Older plugins and
imported scores without paths use conservative filename matching instead.
"""

import asyncio
import os
import re
import shutil
import subprocess
import tempfile
import uuid
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Collection

from ..client.protocols import LaunchClient

ROOT = Path(__file__).resolve().parents[2]
SUPPORTED_EXTENSIONS = {".mscz", ".mscx", ".musicxml", ".mxl", ".xml"}
# Display name, General MIDI program (one-based), clef sign/line pairs.
INSTRUMENTS = {
    "piano": ("Piano", 1, (("G", 2), ("F", 4))),
    "violin": ("Violin", 41, (("G", 2),)),
    "viola": ("Viola", 42, (("C", 3),)),
    "cello": ("Violoncello", 43, (("F", 4),)),
    "flute": ("Flute", 74, (("G", 2),)),
}


def _launch_windows_application(executable: Path, path: Path) -> int:
    """Give the document window a lifetime independent of the MCP host.

    MCP's Windows stdio transport kills its entire job at disconnect, including
    ordinary Popen children. Local WMI starts this user-owned GUI outside that
    caller job; the converter deliberately remains a normal bounded child.
    """
    if os.name != "nt":
        raise RuntimeError("The WMI launcher is only available on Windows.")
    try:
        import pythoncom
        import win32com.client
    except ImportError as exc:
        raise RuntimeError(
            "Windows document launching requires pywin32."
        ) from exc
    pythoncom.CoInitialize()
    service = startup = process_class = parameters = result = None
    try:
        service = win32com.client.GetObject(
            r"winmgmts:{impersonationLevel=impersonate}!\\.\root\cimv2"
        )
        startup = service.Get("Win32_ProcessStartup").SpawnInstance_()
        startup.ShowWindow = 1
        startup.CreateFlags = subprocess.CREATE_BREAKAWAY_FROM_JOB
        process_class = service.Get("Win32_Process")
        parameters = process_class.Methods_(
            "Create"
        ).InParameters.SpawnInstance_()
        # WMI uses CreateProcess command-line parsing, never a command shell.
        parameters.CommandLine = subprocess.list2cmdline(
            [str(executable), str(path)]
        )
        parameters.CurrentDirectory = str(path.parent)
        parameters.ProcessStartupInformation = startup
        result = process_class.ExecMethod_("Create", parameters)
        if int(result.ReturnValue) != 0:
            raise RuntimeError(
                f"Windows could not launch MuseScore independently (WMI code {result.ReturnValue})."
            )
        return int(result.ProcessId)
    except RuntimeError:
        raise
    except Exception as exc:
        # Never fall back to a child that the host could kill with unsaved work.
        raise RuntimeError(
            f"Windows could not launch MuseScore independently: {exc}"
        ) from exc
    finally:
        # Release apartment-bound COM wrappers before leaving this worker thread.
        result = parameters = process_class = startup = service = None
        pythoncom.CoUninitialize()


def _integer(value: object, minimum: int, maximum: int, name: str) -> int:
    if (
        isinstance(value, bool)
        or not isinstance(value, int)
        or not minimum <= value <= maximum
    ):
        raise ValueError(
            f"{name} must be an integer between {minimum} and {maximum}."
        )
    return value


def _text(
    parent: ET.Element, tag: str, value: object, **attributes: str
) -> ET.Element:
    element = ET.SubElement(parent, tag, attributes)
    element.text = str(value)
    return element


def _blank_score(
    title: str,
    instruments: list[str] | None,
    measures: int,
    time_signature: str,
    key_signature: int,
) -> ET.ElementTree:
    if not isinstance(title, str) or not title.strip() or len(title) > 512:
        raise ValueError(
            "title must be a nonempty string of at most 512 characters."
        )
    # ElementTree escapes markup, but XML 1.0 also disallows control characters.
    if any(
        not (
            char in "\t\n\r"
            or 0x20 <= ord(char) <= 0xD7FF
            or 0xE000 <= ord(char) <= 0xFFFD
            or 0x10000 <= ord(char) <= 0x10FFFF
        )
        for char in title
    ):
        raise ValueError(
            "title contains a character that XML cannot represent."
        )
    measures = _integer(measures, 1, 1000, "measures")
    key_signature = _integer(key_signature, -7, 7, "key_signature")
    if not isinstance(time_signature, str) or not re.fullmatch(
        r"[0-9]{1,2}/[0-9]{1,2}", time_signature
    ):
        raise ValueError("time_signature must have the form '4/4'.")
    beats, beat_type = map(int, time_signature.split("/"))
    if not 1 <= beats <= 32 or beat_type not in (1, 2, 4, 8, 16, 32):
        raise ValueError(
            "Time signature numerator must be 1..32 and denominator 1, 2, 4, 8, 16 or 32."
        )
    if instruments is None:
        instruments = ["piano"]
    if (
        not isinstance(instruments, (list, tuple))
        or not 1 <= len(instruments) <= 16
    ):
        raise ValueError(
            "instruments must contain between 1 and 16 instrument names."
        )
    if any(
        not isinstance(name, str) or name.lower() not in INSTRUMENTS
        for name in instruments
    ):
        raise ValueError(
            "Supported instruments: piano, violin, viola, cello, flute."
        )
    names = [name.lower() for name in instruments]

    root = ET.Element("score-partwise", version="4.0")
    _text(ET.SubElement(root, "work"), "work-title", title)
    _text(root, "movement-title", title)
    part_list = ET.SubElement(root, "part-list")
    divisions = 8  # All supported meter denominators have integral durations.
    duration = beats * 4 * divisions // beat_type
    for index, instrument in enumerate(names, 1):
        display, program, clefs = INSTRUMENTS[instrument]
        part_id, instrument_id = f"P{index}", f"I{index}"
        score_part = ET.SubElement(part_list, "score-part", id=part_id)
        _text(score_part, "part-name", display)
        _text(
            ET.SubElement(score_part, "score-instrument", id=instrument_id),
            "instrument-name",
            display,
        )
        _text(
            ET.SubElement(score_part, "midi-instrument", id=instrument_id),
            "midi-program",
            program,
        )
        part = ET.SubElement(root, "part", id=part_id)
        for number in range(1, measures + 1):
            measure = ET.SubElement(part, "measure", number=str(number))
            if number == 1:
                attrs = ET.SubElement(measure, "attributes")
                _text(attrs, "divisions", divisions)
                _text(ET.SubElement(attrs, "key"), "fifths", key_signature)
                time = ET.SubElement(attrs, "time")
                _text(time, "beats", beats)
                _text(time, "beat-type", beat_type)
                if len(clefs) > 1:
                    _text(attrs, "staves", len(clefs))
                for staff, (sign, line) in enumerate(clefs, 1):
                    clef = ET.SubElement(attrs, "clef", number=str(staff))
                    _text(clef, "sign", sign)
                    _text(clef, "line", line)
            for staff in range(1, len(clefs) + 1):
                if staff > 1:
                    _text(
                        ET.SubElement(measure, "backup"), "duration", duration
                    )
                note = ET.SubElement(measure, "note")
                ET.SubElement(note, "rest", measure="yes")
                _text(note, "duration", duration)
                _text(note, "voice", staff)
                if len(clefs) > 1:
                    _text(note, "staff", staff)
    ET.indent(root)
    return ET.ElementTree(root)


class ScoreLauncher:
    """Create native scores and locate opened documents in the broker."""

    def __init__(
        self,
        client: LaunchClient,
        executable: str | Path | None = None,
        runtime: Path | None = None,
        connect_timeout: float = 25,
        poll_interval: float = 0.25,
    ) -> None:
        """Configure the MuseScore executable and discovery timeouts."""
        if connect_timeout < 0 or poll_interval <= 0:
            raise ValueError(
                "connect_timeout must be nonnegative and poll_interval must be positive."
            )
        self.client = client
        self.executable = executable
        self.runtime = (
            Path(runtime) if runtime is not None else ROOT / ".runtime"
        )
        self.connect_timeout = connect_timeout
        self.poll_interval = poll_interval
        self._pending = {}

    def _find_executable(self) -> Path:
        configured = self.executable or os.environ.get("MUSESCORE_EXECUTABLE")
        if configured:
            candidate = Path(configured).expanduser()
            if not candidate.is_absolute() or not candidate.is_file():
                raise ValueError(
                    "MuseScore executable must be an absolute path to an existing file."
                )
            return candidate
        bases = [
            Path(value)
            for variable in ("ProgramFiles", "ProgramFiles(x86)")
            if (value := os.environ.get(variable))
        ]
        if os.name == "nt":
            # MCP stdio clients may omit ordinary environment variables. The
            # standard install location must also work in that minimal env.
            system_drive = Path(os.environ.get("SystemDrive", "C:") + "/")
            bases.extend(
                system_drive / name
                for name in ("Program Files", "Program Files (x86)")
            )
        for base in bases:
            candidate = base / "MuseScore 4" / "bin" / "MuseScore4.exe"
            if candidate.is_file():
                return candidate
        for command in (
            "MuseScore4",
            "mscore4",
            "musescore4",
            "musescore",
            "mscore",
        ):
            candidate = shutil.which(command)
            if candidate:
                return Path(candidate)
        raise RuntimeError(
            "MuseScore executable was not found. Set MUSESCORE_EXECUTABLE to its absolute path."
        )

    @staticmethod
    def _creation_destination(value: object) -> Path | None:
        if value is None:
            return None
        if not isinstance(value, (str, os.PathLike)):
            raise ValueError("path must be an absolute .mscz file path.")
        destination = Path(value)
        if (
            not destination.is_absolute()
            or destination.suffix.lower() != ".mscz"
        ):
            raise ValueError("path must be an absolute .mscz file path.")
        if destination.exists() or destination.is_symlink():
            raise ValueError("Refusing to overwrite an existing score file.")
        if not destination.parent.is_dir():
            raise ValueError(
                "The destination parent directory must already exist."
            )
        return destination.resolve()

    async def create_score(
        self,
        title: str = "Untitled",
        instruments: list[str] | None = None,
        measures: int = 8,
        time_signature: str = "4/4",
        key_signature: int = 0,
        path: str | None = None,
    ) -> dict:
        """Convert a blank MusicXML score to native format and open it."""
        destination = self._creation_destination(path)
        tree = _blank_score(
            title, instruments, measures, time_signature, key_signature
        )
        executable = self._find_executable()
        directory = self.runtime / "generated"
        directory.mkdir(parents=True, exist_ok=True)
        source_path = (directory / f"new-{uuid.uuid4().hex}.musicxml").resolve()
        # Exclusive creation protects existing files even if names collide.
        with source_path.open("xb") as stream:
            tree.write(stream, encoding="utf-8", xml_declaration=True)
        native_path = destination or source_path.with_suffix(".mscz")
        if destination is None:
            await self._convert_native(source_path, native_path, executable)
        else:
            # Conversion can be long. Publish only its complete result, and let
            # the filesystem enforce no-overwrite even if another writer races
            # the initial destination check. Staging on the same volume makes
            # hard-link publication atomic without an unsafe copying fallback.
            with tempfile.TemporaryDirectory(
                prefix=".musescore-mcp-", dir=destination.parent
            ) as staging:
                staged_path = Path(staging) / "score.mscz"
                await self._convert_native(source_path, staged_path, executable)
                try:
                    os.link(staged_path, destination)
                except FileExistsError as exc:
                    raise RuntimeError(
                        "The destination appeared during score creation and was not overwritten. "
                        f"Source and conversion diagnostics remain at {source_path}."
                    ) from exc
                except OSError as exc:
                    raise RuntimeError(
                        f"Could not atomically publish the score without overwriting: {exc}. "
                        f"Source and conversion diagnostics remain at {source_path}."
                    ) from exc
                staged_path.unlink()
        try:
            result = await self._open(native_path, executable)
        except (OSError, RuntimeError) as exc:
            return {
                "success": False,
                "status": "created",
                "created": True,
                "path": str(native_path),
                "source_path": str(source_path),
                "title": title,
                "ready": False,
                "instance_id": None,
                "score_id": None,
                "error": f"The score file was created, but opening it failed: {exc}",
                "message": "The created file is preserved. Open this path after fixing the launch issue; do not create it again.",
            }
        return {
            **result,
            "created": True,
            "title": title,
            "source_path": str(source_path),
        }

    async def _convert_native(
        self, source: Path, destination: Path, executable: Path
    ) -> None:
        if destination.exists():
            raise ValueError(
                "Refusing to overwrite an existing generated score."
            )
        log_path = source.with_suffix(".conversion.log")
        try:
            with log_path.open("xb") as log:
                process = await asyncio.create_subprocess_exec(
                    str(executable),
                    "-o",
                    str(destination),
                    str(source),
                    stdin=subprocess.DEVNULL,
                    stdout=log,
                    stderr=log,
                    creationflags=subprocess.CREATE_NO_WINDOW
                    if os.name == "nt"
                    else 0,
                )
                try:
                    returncode = await asyncio.wait_for(
                        process.wait(), timeout=60
                    )
                except asyncio.TimeoutError as exc:
                    process.kill()
                    await process.wait()
                    raise RuntimeError(
                        f"MuseScore score conversion timed out and was not retried. "
                        f"Source and diagnostics were kept at {source} and {log_path}."
                    ) from exc
                except asyncio.CancelledError:
                    process.kill()
                    await process.wait()
                    raise
        except OSError as exc:
            raise RuntimeError(
                f"Could not run MuseScore score conversion: {exc}. Diagnostics: {log_path}"
            ) from exc
        if (
            returncode
            or not destination.is_file()
            or destination.stat().st_size == 0
        ):
            raise RuntimeError(
                f"MuseScore score conversion failed (exit code {returncode}). "
                f"Source and diagnostics were kept at {source} and {log_path}."
            )

    async def open_score(self, path: str | Path) -> dict:
        """Open a local document without changing the editing selection."""
        if not isinstance(path, (str, os.PathLike)):
            raise ValueError("path must be an absolute score file path.")
        path = Path(path)
        if not path.is_absolute() or not path.is_file():
            raise ValueError(
                "path must be an absolute path to an existing regular file."
            )
        if path.suffix.lower() not in SUPPORTED_EXTENSIONS:
            raise ValueError(
                "Supported score files: .mscz, .mscx, .musicxml, .mxl and .xml."
            )
        return await self._open(path.resolve(), self._find_executable())

    @staticmethod
    def _matches(instance: dict, names: Collection[str]) -> bool:
        name = instance.get("name", instance.get("scoreName"))
        return isinstance(name, str) and name.casefold() in names

    @staticmethod
    def _normalized_path(value: object) -> str | None:
        if not isinstance(value, (str, os.PathLike)) or not value:
            return None
        try:
            path = Path(value)
            if not path.is_absolute():
                return None
            return os.path.normcase(os.path.normpath(str(path.resolve())))
        except (OSError, ValueError):
            return None

    def _matching(
        self, instances: list, normalized: str | None, names: Collection[str]
    ) -> tuple:
        exact, unknown = [], []
        for instance in instances:
            instance_path = self._normalized_path(instance.get("path"))
            if instance_path == normalized:
                exact.append(instance)
            elif instance_path is None and self._matches(instance, names):
                unknown.append(instance)
        return exact, unknown

    async def _instances(self) -> list:
        listing = await self.client.list_instances()
        if "error" in listing or not isinstance(listing.get("instances"), list):
            raise RuntimeError(
                f"Cannot discover MuseScore instances: {listing.get('error', 'invalid broker response')}"
            )
        return listing["instances"]

    async def _launch_application(self, path: Path, executable: Path) -> int:
        if os.name == "nt":
            return await asyncio.to_thread(
                _launch_windows_application, executable, path
            )
        process = subprocess.Popen(
            [str(executable), str(path)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        return process.pid

    async def _open(self, path: Path, executable: Path) -> dict:
        names = {path.name.casefold(), path.stem.casefold()}
        normalized = self._normalized_path(path)
        token = uuid.uuid4().hex
        pending = {"names": names, "ambiguous": False}
        # Equal basenames only conflict when a plugin lacks path metadata.
        # Native absolute paths can disambiguate simultaneous opens reliably.
        for other in self._pending.values():
            if names.intersection(other["names"]):
                other["ambiguous"] = pending["ambiguous"] = True
        self._pending[token] = pending
        try:
            await self.client.ensure_broker()
            before = await self._instances()
            known = {instance["instance_id"] for instance in before}
            existing, unknown_before = self._matching(before, normalized, names)
            base = {
                "success": True,
                "status": "launched",
                "path": str(path),
                "ready": False,
                "instance_id": None,
                "score_id": None,
            }
            if len(existing) == 1 and existing[0].get("scoreId"):
                return {
                    **base,
                    "status": "already_open",
                    "ready": True,
                    "instance_id": existing[0]["instance_id"],
                    "score_id": existing[0]["scoreId"],
                    "message": "This file is already connected. Select its instance explicitly before editing.",
                }
            if existing:
                return {
                    **base,
                    "status": "already_open",
                    "message": "This file is already open, but a unique identified score cannot be selected. "
                    "Call list_musescore_instances and select the intended instance before editing.",
                }
            try:
                await self._launch_application(path, executable)
            except OSError as exc:
                raise RuntimeError(
                    f"Could not launch MuseScore: {exc}"
                ) from exc
            ambiguous_message = (
                "MuseScore was launched, but this filename matches more than one possible target. "
                "Call list_musescore_instances and select the intended instance before editing."
            )
            deadline = asyncio.get_running_loop().time() + self.connect_timeout
            previous = None
            while asyncio.get_running_loop().time() < deadline:
                try:
                    current = await self._instances()
                except (RuntimeError, OSError) as exc:
                    return {
                        **base,
                        "message": f"MuseScore was launched, but connection discovery failed: {exc}. "
                        "Call list_musescore_instances before editing; do not repeat the launch automatically.",
                    }
                exact, unknown = self._matching(current, normalized, names)
                if len(exact) > 1:
                    return {**base, "message": ambiguous_message}
                if exact:
                    candidates = [i for i in exact if i.get("scoreId")]
                else:
                    # A matching absolute path takes priority over unknown-path
                    # names. Without one, retain the older ambiguity guards.
                    if unknown and (
                        unknown_before
                        or pending["ambiguous"]
                        or len(unknown) > 1
                    ):
                        return {**base, "message": ambiguous_message}
                    candidates = [
                        i
                        for i in unknown
                        if i["instance_id"] not in known and i.get("scoreId")
                    ]
                if len(candidates) == 1:
                    candidate = candidates[0]
                    identity = (candidate["instance_id"], candidate["scoreId"])
                    if identity == previous:
                        return {
                            **base,
                            "status": "connected",
                            "ready": True,
                            "instance_id": identity[0],
                            "score_id": identity[1],
                            "message": "The score is connected. Select its instance explicitly before editing.",
                        }
                    previous = identity
                else:
                    previous = None
                await asyncio.sleep(
                    min(
                        self.poll_interval,
                        max(0, deadline - asyncio.get_running_loop().time()),
                    )
                )
            return {
                **base,
                "message": "MuseScore was launched, but a unique new bridge connection was not confirmed in time. "
                "In the score's MuseScore MCP panel, click Start bridge (启动桥接) if the bridge is stopped. "
                "Call list_musescore_instances before editing; do not repeat the launch automatically.",
            }
        finally:
            self._pending.pop(token, None)
