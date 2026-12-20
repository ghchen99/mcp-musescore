# Multi-score bridge for MuseScore Studio 4.7.8

Run the commands from the repository root. This branch builds on [upstream v0.3.0](https://github.com/ghchen99/mcp-musescore/tree/v0.3.0).

## Changes

Each MuseScore process connects outward to one local broker instead of competing to listen on port 8765. Scores have distinct instance and document IDs. The MCP server includes tools to list and select open scores, six file operations and six polyphonic voice operations. Selection belongs to the MCP server session and does not depend on the foreground window.

Opening a score adds the **MCP** tab alongside **Properties**, **Layout** and **Palettes** in the left sidebar. Click **Start bridge** (启动桥接) in each window you want to connect. The panel is in Chinese when that is the first interface language, and in English otherwise; this documentation gives both labels. The bridge runs independently of the panel, so you can close the panel without leaving a floating dialog on your desktop.

## Install

```powershell
uv sync --frozen
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/install-windows.ps1
```

The installer preserves unrelated configuration and backs up replaced files to `.runtime/install-backup-<timestamp>/`. It installs:

- `musescore-mcp-websocket.qml` as `Documents/MuseScore4/Plugins/musescore-mcp-multi.qml`.
- `MuseScoreBridgeState.js` and `mcp-dock-panel.qml` beside the QML plugin.
- `manifest.json` and `main.js` under the MuseScore user extensions directory in `mcp-autostart/`.
- Two actions in `%LOCALAPPDATA%/MuseScore/MuseScore4/extensions/config.json`. The main plugin uses `manually` and the [score-open hook](../autostart/README.md) uses `onpost_project_opened`.

The previous `musescore-mcp-websocket.qml` action is disabled while its file is retained. Custom locations can be supplied as `-PluginDirectory` and `-ExtensionConfig`.

Configure the MCP host with an absolute Python and server path. UTF-8 is required for Windows stderr. For Codex, replace these example paths:

```powershell
codex mcp add musescore --env PYTHONUTF8=1 --env PYTHONIOENCODING=utf-8 --env 'MUSESCORE_EXECUTABLE=C:/Program Files/MuseScore 4/bin/MuseScore4.exe' -- C:/path/mcp-musescore/.venv/Scripts/python.exe -X utf8 C:/path/mcp-musescore/server.py
```

After installation, save your work and restart MuseScore. Check **Home → Plugins → Enabled** for **MuseScore MCP (multi-score)** and **MCP panel on score open**. The **MCP** tab appears in the **Score** view. To reopen it after closing, choose **Plugins → MuseScore MCP (multi-score)**. Click **Reconnect** (重连) to reconnect or **Stop** (停止) to disconnect this window. Restart the MCP host if its tool catalog has changed.

## Use

1. Open a score and click **Start bridge** (启动桥接). Then call `list_musescore_instances` for names, titles, measure/staff counts, and IDs. The first call starts the broker if necessary. If the list is empty, check the panel status and list again after the next connection attempt.
2. Call `select_musescore_instance(instance_id=...)` for the score to edit.
3. Use the note, rest, lyric, measure, navigation, tempo, instrument, and render tools against that selected target.
4. `get_score(instance_id=...)` reads another score without changing the selected editing target.

A single connected score may be selected implicitly. Several scores require explicit selection. Titles are not unique identifiers. A closed or replaced document invalidates the selection; commands never fall back to another window. Unknown edit outcomes are not retried automatically.

## Polyphonic voices in one staff

These tools address independent rhythms in voices **1–4 on the same staff**. A voice is not an instrument or a separate staff. Staff indexes start at **0**; on a piano-only score, the upper/right-hand staff is 0 and the lower/left-hand staff is 1, each with its own four voices. Measure numbers in these tools start at **1**. `offset_ticks` counts from the start of that measure, with **480 ticks per quarter note**.

| Tool | Behavior |
| --- | --- |
| `get_voice_content` | Read one `staff` and `voice` over `first_measure` through inclusive `last_measure`; omitting the end reads through score end. Returns notes/chords, rests, absolute tick positions, durations, and track identity without editing. |
| `create_voice` | Activate a voice over an inclusive measure range by filling its wholly empty measures with rests. Occupied measures are preserved. |
| `clear_voice` | Clear the chosen voice over complete measures. Voices 2–4 become empty; voice 1 keeps the rests required by MuseScore. |
| `add_voice_note` | Write a `pitch` and `duration` at explicit `staff`, `voice`, `measure`, and `offset_ticks`. `add_to_chord=true` stacks a pitch only on a chord with the same exact onset and duration. |
| `add_voice_rest` | Write a rest at the same explicit position in the chosen voice. |
| `add_voice_tie` | Tie the chord at `staff`, `voice`, `measure`, `offset_ticks` to the same `pitches` (default: all common ones) in the directly following chord of that voice, also across a barline. Both chords must exist. Add ties last: the other voice tools reject tied notes. |
| `remove_voice_tie` | Remove the ties that start at a chord; the notes stay. |
| `find_voice_tie_candidates` | List repeated pitches that could be tied, without an edit. |
| `write_voice_notes` | Write many notes, chords and rests in one call and one undo step. |
| `clear_voice_range` | Turn part of a measure into rests. |
| `exchange_voices` | Exchange `voice_a` and `voice_b` within one `staff` over an inclusive range of complete measures; omitting `last_measure` includes the rest of the score. Use the full score, not an extracted part. |

Read the target voices first: a write replaces notation at that position in the chosen voice. Other voices and staves are checked for unintended changes. Each write must fit inside one measure. Overlapping tuplets or tied notes, and insertion inside an existing sustained note, are rejected. A new onset inside a rest/gap is created by splitting the preceding silence; this requires a 1/128-note grid (15 ticks with the current division). Duration is a positive `{numerator, denominator}` fraction with a power-of-two denominator and a whole number of ticks, up to four whole notes and bounded by the current measure. Drum-staff voice behavior has not been validated.

MuseScore has four fixed voice slots per staff. `create_voice` makes an unused slot explicit with rests spanning each empty measure; it does not add a fifth voice. Regular meters usually produce a whole-measure rest; irregular meters may require several rests. `clear_voice` removes the content from a slot, not the slot itself, and rejects selected voice contents containing ties or tuplets. Writing a note can reactivate a cleared voice without a separate creation call. Voice 1 must retain sufficient rests to fill the measure.

The explicit note/rest tools do not depend on the UI selection or advance the legacy cursor workflow; only adding a tie, also for a split length such as 5/8, selects the tied notes. Existing `add_note`/`add_rest` conventions remain unchanged, and legacy `get_score` analysis still uses **0–3** voice indexes; these voice tools use **1–4**. Voice edits do not save automatically: call `save_score` when ready. Call these tools directly; `processSequence` does **not** accept their QML actions.

For example: “在钢琴右手第 3 小节保留第一声部旋律，在第二声部叠加两个二分音符 C4、G3，然后保存。” Or: “把右手第 5–8 小节的第 2、3 声部互换，左手保持原样。” To manage voice content: “在右手前八小节启用第二声部；清空右手第 9–12 小节的第三声部。”

After a plugin update, save your work and restart MuseScore to refresh cached QML. Start the bridge from each new window you want to use.

## File operations

| Tool | Behavior |
| --- | --- |
| `create_score` | Create and open a native `.mscz`; optional absolute `path`, title, instruments, measures, meter, and key signature. Defaults to `.runtime/generated/` when no path is supplied. |
| `open_score` | Open an absolute local `.mscz/.mscx/.musicxml/.mxl/.xml` path; return its instance when it can be identified. An already-connected exact path reuses that instance. |
| `get_score_file_info` | Read the actual document path, document ID, native-format flag, and `modified` state. |
| `save_score` | Save changes to the open native `.mscz/.mscx` file and verify its saved state/disk output. |
| `save_score_copy` | Copy a complete, saved, clean `.mscz` to another `.mscz` path. Unsaved changes require an explicit `save_score` first. |
| `export_score` | Export a selected or explicit instance to a supported audio, image, PDF, MusicXML or MIDI file. |

When `open_score` or `create_score` launches a window, click **Start bridge** (启动桥接) in that window. If the result has `ready: false` and the file is open, start the bridge, call `list_musescore_instances`, then select the intended instance. Avoid launching or creating the file a second time.

Creation supports piano (two staves), violin, viola, cello, and flute, including combinations. Existing output folders are required. New-score creation never overwrites a file. Copy/export refuse existing files unless `overwrite=true`. Exports use the [upstream destination policy](tools.md). Set `MUSESCORE_EXPORT_DIRS` to the allowed output folders, separated by semicolons on Windows. MSCZ copies and PDF, MID, MXL and MusicXML exports are published atomically from staging on the same filesystem; a filesystem without hard-link support reports an error instead of falling back to an unsafe overwrite. Starting/opening a score does not change the selected editing target.

On Windows, interactive MuseScore windows are launched independently through the local Windows process service. They must survive the MCP host's process cleanup on disconnect/restart; bounded converter subprocesses remain tied to the request. This uses the Windows-only `pywin32` dependency and does not install a service or scheduled task.

Saving a copy preserves the open document's path; use `open_score` and then select the returned instance to work on the copy. Imported, unsaved, and cloud scores need a native save in MuseScore before `save_score` or native-copy operations. They can still use the supported export formats. Copying `.mscx` is deliberately unsupported because it can depend on separate resource files.

The public `newScore()` is incomplete in MuseScore 4.7.5, so creation uses a generated MusicXML template and MuseScore's native CLI converter. The public `writeScore()` is export, not Save As. Its native MSCZ/MSCX export route calls an unimplemented writer and opens an error dialog, so this fork never uses it for native copies. Normal save uses `file-save`; native copies preserve bytes of a verified clean MSCZ file. Non-native exports use `writeScore()` with the expected document ID. File state is read through the internal, read-only `MuseScore.AppShell.MainWindowTitleProvider`, tested on 4.7.5. Unsupported file-state access fails safely.

Official implementation references: [file state](https://github.com/musescore/MuseScore/blob/v4.7.5/src/appshell/qml/MuseScore/AppShell/mainwindowtitleprovider.cpp), [plugin export helper](https://github.com/musescore/MuseScore/blob/v4.7.5/src/project/internal/engravingpluginapihelper.cpp), [native save actions](https://github.com/musescore/MuseScore/blob/v4.7.5/src/project/internal/projectactionscontroller.cpp).

## Architecture

```text
MuseScore A / QML ─┐
                  ├─ /plugin → broker 127.0.0.1:8766 ← /client ─ MCP stdio server
MuseScore B / QML ─┘
```

The broker binds only loopback and rejects WebSocket requests with browser Origin headers. This is a local bridge, not an authenticated service for untrusted local processes. `/health` identifies the protocol. Registered plugins send metadata and heartbeats. Requests carry a correlation ID and expected document ID.

Commands serialize within each MuseScore instance, while separate instances can operate concurrently. Already-sent writes retain their lock until response or timeout; disconnected clients' queued, unsent commands are discarded. Reconnecting plugins keep their process IDs. Opening a different document rotates its document ID.

`src/client/websocket_client.py` and `tests/mock_musescore.py` retain the old direct protocol for regression tests. Production `server.py` uses `src/client/multi_client.py` and `src/bridge/broker.py`.

## Verification

```powershell
uv run --frozen pytest -q --no-musescore
node dev/check_plugin_js_syntax.js
node tests/test_plugin_bridge.cjs
node tests/test_plugin_files.cjs
node tests/test_plugin_voices.cjs
node tests/test_notation_integrity.cjs
.venv/Scripts/python.exe -X utf8 scripts/verify-live.py
```

Before the rebase, on 2026-12-12 the dock appeared automatically both when launching with a file and when opening a recent score from Home. On 4.7.8, a ping succeeded with the dock closed. Reopening from Plugins retained the connection, reconnecting kept one instance, and stopping removed it from the broker. Start the bridge manually for each new window used by the live scripts below.

With the previous automatic connection design on 2026-10-12, **211 Python tests passed**, with one Windows symlink test skipped because the required OS privilege was unavailable. All three Node QML harnesses passed, including 26 voice scenario groups. Real MuseScore tests using the same stdio MCP command configured in Codex confirmed:

- Two newly opened test scores connected without menu clicks and were independently readable.
- Both reconnected after broker restart, retaining their instance IDs.
- Selecting two-measure score B and then reading three-measure score C did not change the edit target.
- Appending one measure changed B to three measures; C's full score analysis stayed identical.
- Undo restored B's full analysis to its original two-measure state; C remained identical.
- Created a piano/flute score at a Unicode path (three measures, three staves, 6/8, one sharp), appended a measure, and saved four measures to the native file with `modified=false`.
- Copied its complete MSCZ without changing the open document path; refused an existing destination and preserved its bytes.
- Exported valid MusicXML, compressed MusicXML, PDF, and MIDI files; reopened the native copy and verified four measures/three staves without changing the selected source instance.
- Read and wrote four simultaneous voices with independent rhythms, chord stacking, rests, separate piano staves, and new onsets inside empty/resting voices.
- Exchanged voices over one measure and restored all notation with one undo; created/cleared/reactivated voices while preserving other voices and staves, including voice 1's required rests.
- Rejected invalid voice/staff/measure positions and cross-bar writes without changing notation; native MSCX retained all four voices, read operations preserved the clean save state, and PDF export succeeded.
- Verified creation, clearing, and voice-1 rest coverage separately in an irregular 5/8 meter.

`verify-live.py` is read-only. `verify-live-isolation.py` edits and undoes only the uniquely named disposable `MCP-auto-B.musicxml` / `MCP Auto B` and `MCP-auto-C.musicxml` / `MCP Auto C` probes. It refuses missing or ambiguous probes. The local report is `.runtime/live-isolation.json`. Other inherited editing tools have not all been tested in real MuseScore.

`scripts/verify-live-files.py` creates its own disposable score and validates all six file tools through a fresh stdio MCP session. It saves a report under `verification/files-<uuid>/`; it opens test windows and should be run only when performing a live integration check.

`scripts/verify-live-voices.py` creates a disposable three-measure piano score and checks four simultaneous voices, different rhythms, chords/rests, independent staves, new off-beat onsets, measure-limited exchange and undo, activation/clearing/reactivation of voices, rejected edits, native MSCX voice persistence, clean read state, and PDF export. It records every call and any failure under `verification/voices-<uuid>/`; it never selects an existing user score.

The successful six-tool voice run is recorded at `verification/voices-3cea63a428764444b8818c730fed461c/report.json`. The separate 5/8 check uses `scripts/verify-live-voice-meter.py`, with its successful report at `verification/voice-meter-aa4000853c9e4e80bdd49cecb0b54754/report.json`.

Upstream v0.3.0 and this fork both invoke `action://notation/undo` without wrapping it as a new edit transaction.

## Troubleshooting and limits

- **No instances:** open the dock plugin, click **Start bridge** (启动桥接), then call the list tool. Existing MuseScore processes can cache old plugin code, so restart MuseScore after updating the QML file.
- **Old tool list:** restart Codex or the MCP host. Existing chats may still expose a previous tool catalog, including the 35-tool version without polyphonic voice tools.
- **Port conflict:** inspect `.runtime/broker.log`; this fork uses 8766. An incompatible service is reported rather than reused.
- **Python updates:** restart only the identified `src/bridge/broker.py` process to load changed source. Plugins reconnect automatically.
- **QML updates:** restart MuseScore after saving work; existing processes cache compiled code.
- **Score paths:** the native application model supplies known local document paths. Paths remain null for unsaved/cloud scores or when that internal model is unavailable.
- **Connection lifecycle:** MuseScore's WebSocket API has no error/close callback. Health checks and generation tracking mitigate failed attempts; a broker exit between the health check and socket open can still leave a native failed socket until MuseScore exits.
- **Scope:** separate MuseScore windows/processes. `open_score` and `create_score` launch/connect documents; editing tools operate on connected instances.

To keep only manual panel opening, disable **MCP panel on score open** in Home → Plugins. To remove this fork, also disable **MuseScore MCP (multi-score)** and restore the desired MCP host configuration. Reinstalling enables both entries. Backups live in `.runtime/install-backup-<timestamp>/`.
