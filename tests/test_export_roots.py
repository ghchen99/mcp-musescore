import asyncio
from typing import cast

import pytest
from fastmcp import FastMCP
from fastmcp.exceptions import ToolError

from src.client import MuseScoreClient
from src.tools.arranging import setup_arranging_tools


class FakeClient:
    async def request(self, action, params):
        return {"success": True, "path": params["path"]}


def export(tmp_path, monkeypatch, path):
    monkeypatch.setenv("MUSESCORE_EXPORT_DIRS", str(tmp_path / "ok"))
    mcp = FastMCP("t")
    setup_arranging_tools(mcp, cast(MuseScoreClient, FakeClient()))
    return asyncio.run(mcp.call_tool("export_score", {"path": str(path)}))


def test_export_inside_allowed_folder(tmp_path, monkeypatch):
    (tmp_path / "ok").mkdir()
    export(tmp_path, monkeypatch, tmp_path / "ok" / "a.pdf")


def test_export_outside_refused(tmp_path, monkeypatch):
    (tmp_path / "ok").mkdir()
    with pytest.raises(ToolError, match="only go inside"):
        export(tmp_path, monkeypatch, tmp_path / "a.pdf")


def test_export_traversal_refused(tmp_path, monkeypatch):
    (tmp_path / "ok").mkdir()
    with pytest.raises(ToolError, match="only go inside"):
        export(tmp_path, monkeypatch, tmp_path / "ok" / ".." / "a.pdf")


def test_export_symlink_refused(tmp_path, monkeypatch):
    (tmp_path / "ok").mkdir()
    (tmp_path / "ok" / "l.pdf").symlink_to(tmp_path / "x.pdf")
    with pytest.raises(ToolError, match="symbolic"):
        export(tmp_path, monkeypatch, tmp_path / "ok" / "l.pdf")


def test_existing_png_pages_refused(tmp_path, monkeypatch):
    (tmp_path / "ok").mkdir()
    (tmp_path / "ok" / "a-1.png").write_text("x")
    with pytest.raises(ToolError, match="already exist"):
        export(tmp_path, monkeypatch, tmp_path / "ok" / "a.png")
