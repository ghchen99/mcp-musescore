"""Check rest creation and deletion in a disposable irregular-meter score."""

import asyncio
import json
import sys
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from fastmcp import Client

from server import mcp


async def main() -> None:
    """Verify voice edits on a disposable irregular-meter score."""
    root = Path(__file__).resolve().parents[1]
    output = root / "verification" / ("voice-meter-" + uuid.uuid4().hex)
    output.mkdir(parents=True)
    report = {"passed": False, "directory": str(output), "calls": []}
    try:
        async with Client(mcp, timeout=100) as client:

            async def call(name: str, **args: object) -> dict:
                value = (await client.call_tool(name, args)).data
                report["calls"].append(
                    {"tool": name, "arguments": args, "result": value}
                )
                (output / "report.json").write_text(
                    json.dumps(report, ensure_ascii=False, indent=2),
                    encoding="utf8",
                )
                assert (
                    not value.get("error")
                    and value.get("status") != "error"
                    and value.get("success", True)
                ), value
                return value.get("result", value)

            created = await call(
                "create_score",
                title="MCP 5-8 voice verification",
                instruments=["flute"],
                measures=2,
                time_signature="5/8",
                path=str(output / "meter.mscz"),
            )
            assert created["ready"], created
            report["created"] = created
            await call(
                "select_musescore_instance", instance_id=created["instance_id"]
            )
            await call("save_score")

            async def content(voice: int) -> dict:
                return await call("get_voice_content", staff=0, voice=voice)

            before = await content(1)
            await call("create_voice", staff=0, voice=2)
            after = await content(2)
            for measure in after["measures"]:
                assert measure["endTick"] - measure["startTick"] == 1200
                assert all(
                    element["name"] == "Rest" for element in measure["elements"]
                )
                assert (
                    sum(
                        element["durationTicks"]
                        for element in measure["elements"]
                    )
                    == 1200
                ), measure
            assert await content(1) == before
            await call("clear_voice", staff=0, voice=2)
            assert all(
                not measure["elements"]
                for measure in (await content(2))["measures"]
            )
            await call("add_voice_note", staff=0, voice=1, measure=1, pitch=60)
            await call(
                "clear_voice", staff=0, voice=1, first_measure=1, last_measure=1
            )
            cleared = (await content(1))["measures"][0]
            assert all(
                element["name"] == "Rest" for element in cleared["elements"]
            )
            assert (
                sum(element["durationTicks"] for element in cleared["elements"])
                == 1200
            )
            await call("save_score")
            report["passed"] = True
    finally:
        (output / "report.json").write_text(
            json.dumps(report, ensure_ascii=False, indent=2), encoding="utf8"
        )
        print(
            json.dumps(
                {
                    "passed": report["passed"],
                    "report": str(output / "report.json"),
                }
            )
        )


if __name__ == "__main__":
    asyncio.run(main())
