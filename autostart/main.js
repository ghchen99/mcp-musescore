const Log = require("MuseApi.Log");
const Engraving = require("MuseApi.Engraving");

function main() {
    // MuseScore 4.7 performPoint() passes an action:// URI directly to its
    // manifest lookup. This hook deliberately uses that scheme, then starts
    // the dock action through the normal dispatcher. Only a button connects.
    Log.info("MuseScore MCP: opening panel after score opened");
    Engraving.cmd("action://extensions/v1/musescore-mcp-multi.qml?action=main");
}
