# Native notation revision

These tools reorganize voices directly in the selected MuseScore document. They do not import, export, open or save score files. Register them with `setup_notation_revision_tools(mcp, client)` from `src.tools.voices_revision`; the loaded QML bridge must implement the corresponding actions.

Call `list_musescore_instances` and explicitly `select_musescore_instance` first. **Staff, part and voice indices in this extension are zero based. Voices are `0..3`, unlike the older voice tools' `1..4`.** Ticks are absolute positions from score start; use the division and measure boundaries returned by the reader.

| Tool | Purpose and input |
| --- | --- |
| `read_notation_events` | Read `{sources: [{staff, voice}]}`; omit `sources` for every track. Returns events, individual-note tie endpoints, spelling, velocities, measure boundaries, part metadata and a source fingerprint. Does not edit. |
| `apply_notation_plan` | Apply `{plan: {expected, sources, targets}}` to merge voices or move their musical content between existing staves. The plan covers the entire score. |
| `arrange_notation_parts` | Apply `{plan: {expected, order?, names?}}`. `order` is a permutation of every original part index; `names` contains `{partIndex, longName, shortName}`. Name indices refer to the order before this operation. At least one operation is required. |
| `finish_notation_layout` | Apply `{plan: {expected, initialKeys?, title?}}` to finish initial key signatures and the visible opening title. At least one operation is required. |

## Identity and stale-state checks

Every mutation requires `expected.scoreId`, `expected.nstaves` and `expected.nmeasures`. The Python client rejects a score ID that differs from its explicit selection; the native bridge checks the actual document again before editing.

`apply_notation_plan` additionally requires `expected.endTick` and `expected.sourceFingerprint` from a fresh read of **exactly the same source tracks**. Copy the returned fingerprint unchanged. Every destination must also be included in that read and in `sources`, including newly added, empty destination tracks. Append instruments before reading and preparing the plan.

`finish_notation_layout` accepts an optional `expected.sourceFingerprint`; it must come from a full-score read with `sources` omitted. Part arrangement checks identity and structure but does not accept this fingerprint field.

## Whole-score plans

Each target is `{staff, voice, events}`. Its events have this shape:

```json
{
  "tick": 0,
  "durationTicks": 480,
  "notes": [{
    "pitch": 60,
    "tpc1": 14,
    "tpc2": 14,
    "userVelocity": 0,
    "veloType": 0,
    "tieForward": false
  }]
}
```

Use `notes: []` for a rest. Each target must have contiguous, nonoverlapping coverage from tick `0` to `expected.endTick`, with explicit rests and events split at every measure boundary. Durations must be ordinary or dotted note values supported by the bridge. A forward tie needs an immediately adjacent note with the same pitch and spelling. Duplicate pitches within a chord are rejected.

Sources omitted from `targets` are cleared; unused secondary voices become inactive. The bridge compares source and target musical events after collapsing ties, preserving attacks, releases, pitches, spelling and attack velocity/type across redistribution. Exact duplicate unisons may merge. It reconstructs individual ties, verifies the written events and checks that unrelated voices are unchanged. Mutations use native undo transactions; verification failures roll back.

Tuplets, grace notes, lyrics and unsupported complex note/chord attachments or note-anchored spanners are rejected in the affected tracks. This is a constrained notation rewrite, not a general copy/paste operation for every MuseScore element. It requires existing destination staves, a full-score timeline and a matching native bridge. Part naming and reordering require the corresponding MuseScore 4.7 APIs.

## Finishing keys and title

`initialKeys` contains `{staff, key, expectedKey?}`. Keys are signed integers `-7..7` and apply only at tick `0`. A missing key can be inserted; an equal existing key is retained. Replacing a different existing key requires an explicit `expectedKey`. Whenever supplied, `expectedKey` must match both the existing actual and concert keys, or the implicit staff key if no signature exists. This handles MuseScore generating a default C-major signature when a newly added staff is reopened. The tool writes identical actual and concert keys; it is intended for non-transposing staves, not transposition.

`title` contains `{expectedText, newText}`. It updates exactly one matching title-style text element in an opening vertical frame, preserving its text style. A missing or ambiguous match is rejected. This changes the visible title, not arbitrary score text or file metadata. The operation verifies all note events remain unchanged.

Errors may arrive in a native response envelope as `status: "error"` or inside `result.error`; inspect those as well as MCP errors. Do not replay an edit after a timeout or uncertain response. Read the selected document to establish its actual state first. Save explicitly using the normal save tools when the revision is ready.

## Tests

From the repository root, using its Python environment:

```powershell
.\.venv\Scripts\python.exe -X utf8 -m pytest tests/test_notation_revision_tools.py -q
node tests/test_notation_integrity.cjs
```

The Python tests exercise validators and the actual FastMCP tool protocol with a mock broker, without opening or changing scores. They cover explicit selection, malformed plans, tie continuity, ambiguous targets, arrangement validation, title/key restrictions and strict `expectedKey` typing. The JavaScript tests check native notation integrity logic. Complete QML integration and engraving still require an actual MuseScore verification run.
