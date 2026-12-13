"""Exercise file tools using a newly created disposable score only."""

import asyncio
import hashlib
import json
import os
import sys
import uuid
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

from fastmcp import Client
from fastmcp.client.transports import StdioTransport


def native_measures(path: Path) -> int:
    """Count measures on the first staff in a saved MuseScore archive."""
    with zipfile.ZipFile(path) as archive:
        names = [name for name in archive.namelist() if name.endswith(".mscx")]
        root = ET.fromstring(archive.read(names[0]))
        return len(root.findall("./Score/Staff")[0].findall("Measure"))


async def main() -> None:
    """Exercise save, copy and export on a disposable score."""
    root = Path(__file__).resolve().parents[1]
    output = root / "verification" / ("files-" + uuid.uuid4().hex)
    output.mkdir(parents=True)
    report = {"directory": str(output)}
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
    async with Client(transport, timeout=100) as mcp:

        async def call(name: str, **args: object) -> dict:
            payload = (await mcp.call_tool(name, args)).data
            print(
                json.dumps(
                    {"tool": name, "result": payload}, ensure_ascii=False
                ),
                flush=True,
            )
            assert (
                isinstance(payload, dict)
                and "error" not in payload
                and payload.get("status") != "error"
            ), payload
            assert payload.get("success", True), payload
            return payload

        report["tools"] = len(await mcp.list_tools())
        created = await call(
            "create_score",
            title="MCP 文件操作验证",
            instruments=["piano", "flute"],
            measures=3,
            time_signature="6/8",
            key_signature=1,
            path=str(output / "新建乐谱.mscz"),
        )
        report["created"] = created
        (output / "report.json").write_text(
            json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
        )
        assert created["ready"], created
        score_id = created["instance_id"]
        original = Path(created["path"])
        assert native_measures(original) == 3
        await call("select_musescore_instance", instance_id=score_id)
        await call("append_measure", count=1)
        info = (await call("get_score_file_info", instance_id=score_id))[
            "result"
        ]
        assert info["modified"] and info["isNative"]
        report["saved"] = await call("save_score", instance_id=score_id)
        assert native_measures(original) == 4
        info = (await call("get_score_file_info", instance_id=score_id))[
            "result"
        ]
        assert info["modified"] is False
        copy = output / "另存副本.mscz"
        report["copy"] = await call(
            "save_score_copy", path=str(copy), instance_id=score_id
        )
        assert native_measures(copy) == 4
        info = (await call("get_score_file_info", instance_id=score_id))[
            "result"
        ]
        assert Path(info["path"]) == original and info["modified"] is False
        digest = hashlib.sha256(copy.read_bytes()).hexdigest()
        refused = (
            await mcp.call_tool(
                "save_score_copy", {"path": str(copy), "instance_id": score_id}
            )
        ).data
        assert refused.get("success") is False and refused.get("error"), refused
        assert hashlib.sha256(copy.read_bytes()).hexdigest() == digest
        report["overwrite_refused"] = True
        for suffix in (".musicxml", ".pdf", ".mid", ".mxl"):
            destination = output / ("导出" + suffix)
            await call(
                "export_score", path=str(destination), instance_id=score_id
            )
            assert destination.stat().st_size > 0
        xml = ET.parse(output / "导出.musicxml")
        assert len(xml.getroot().findall("./part")[0].findall("measure")) == 4
        assert (output / "导出.pdf").read_bytes().startswith(b"%PDF")
        assert (output / "导出.mid").read_bytes().startswith(b"MThd")
        reopened = await call("open_score", path=str(copy))
        report["opened_copy"] = reopened
        assert reopened["ready"] and reopened["instance_id"] != score_id
        listing = await call("list_musescore_instances")
        assert listing["selected_instance_id"] == score_id
        analysis = await call(
            "get_score", instance_id=reopened["instance_id"], format="json"
        )
        assert analysis["numMeasures"] == 4 and len(analysis["staves"]) == 3
        report["passed"] = True
    # Closing a stdio MCP client terminates its Windows process job. Scores
    # opened by the file tools must remain independent, including unsaved work.
    sys.path.insert(0, str(root))
    from src.client.multi_client import MultiMuseScoreClient

    remaining = await MultiMuseScoreClient().list_instances()
    ids = {item["instance_id"] for item in remaining.get("instances", [])}
    assert {score_id, reopened["instance_id"]} <= ids, (
        "MuseScore windows closed with the MCP session"
    )
    report["survives_mcp_disconnect"] = True
    (output / "report.json").write_text(
        json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8"
    )
    print(
        json.dumps(
            {"passed": True, "report": str(output / "report.json")},
            ensure_ascii=False,
        )
    )


asyncio.run(main())
