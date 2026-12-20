# Tool reference

[Overview](../README.md) · [Setup](setup.md) · [Tools](tools.md) · [Repeats & drum charts](drum-charts.md) · [Skills](skills.md) · [Development](development.md) · [Troubleshooting](troubleshooting.md)

Bars are named as printed in the score, the way the user names them, and staff indices are 0-based throughout. Ranges are inclusive (`start_measure`..`end_measure`, `first_staff`..`last_staff`). A pickup bar is bar 0. A number printed on two bars (a split bar, or a section that counts from 1 again) is `12a` and `12b`; a bare `12` is then refused with a question. A bar that isn't printed (e.g. 10 after `number_bars_as_played` jumps from 8 to 17) is refused with the score's numbering. Tools reply in printed bars too; positions in the score stay inside the server.

Repeats, drum charts and drum notation have [their own page](drum-charts.md).

## Multiple windows and native notation

Open a score and click **Start bridge** (启动桥接) on the **MCP** tab next to Properties, Layout and Palettes. Each new window has its own bridge. Closing the tab keeps the bridge connected. Use **Plugins → MuseScore MCP (multi-score)** to show it again.

- Call `list_musescore_instances`, then `select_musescore_instance` with the exact instance ID. Select again after reopening or replacing a score. Use `get_score(instance_id=..., format="json")` to read another score without changing the edit target.
- `create_score` and `open_score` launch a window. When `ready` is false, start the bridge there and list instances again. Check the document with `get_score_file_info`. Use `save_score` for native scores or `save_score_copy` for a clean MSCZ copy. `export_score` accepts an optional instance ID. The same export directory policy applies to all formats.
- Use `get_voice_content` before `create_voice`, `clear_voice`, `add_voice_note`, `add_voice_rest`, `add_voice_tie` or `exchange_voices`. These and the other voice tools below use voice slots 1–4 and measure positions starting at 1, including the pickup. A write replaces the contents at the specified position. `add_voice_tie(staff, voice, measure, offset_ticks, pitches)` only ties existing notes to the next chord of that voice, also across a barline; add ties last, because the other voice tools reject tied notes.
- `write_voice_notes(staff, voice, events)` - Write up to 500 notes, chords and rests of one voice in one call and one undo step, e.g. whole bars. Each event has `measure`, `offset_ticks`, `duration`, `pitches` (MIDI numbers, or names such as `"Cb3"` that also fix the spelling; `[]` is a rest) and `tie` (to the next chord). Either every event is written or none.
- `clear_voice_range(staff, voice, measure, duration, offset_ticks)` - Turn part of a measure into rests. Chords that start in it go entirely; a chord held into it is shortened.
- `find_voice_tie_candidates(staff, voice, first_measure, last_measure, barlines_only)` - List repeated pitches that could be tied, without changing anything. Choose the ones that are really held.
- `remove_voice_tie(staff, voice, measure, offset_ticks, pitches)` - Remove the ties that start at a chord; the notes stay.
- **Shorter over longer:** `add_voice_note`, `add_voice_rest` and `write_voice_notes` replace a longer note that starts in the written time entirely; what remains of it becomes a rest. A position inside an existing note is refused: shorten that note with `clear_voice_range` first.
- **Lengths:** a length that no single note can show (5/8) is written as tied notes. A failed voice command is reported as a tool error.
- Use `read_notation_events` before `apply_notation_plan`, `arrange_notation_parts` or `finish_notation_layout`. These plans use zero-based voices and staff indices. Keep the document identity and fingerprint returned by the read. Use `apply_pedal_plan`, `apply_let_ring_plan` and `apply_staff_text_plan` for their respective markings.
- Read `read_tablature_state` before using `apply_tablature_plan` or `apply_attack_relocation_plan`. Review edits before saving. The local commands run individually outside the sequence tool.

## Reading the Score
- `get_score(start_measure, end_measure, staves, format)` - Read the score as LilyPond (`format="json"` for the raw analysis), 16 measures at a time by default, optionally only some staves. Each staff is reported with its instrument name, and markings such as dynamics and chord symbols are listed per measure, along with the measure's own markers (Segno, Coda, To Coda, Fine), jumps (D.S. al Coda…) and line, page and section breaks. A chord symbol imported from MusicXML shows as `Harmony (name not readable: save the score, close it and open it again; saving alone is not enough)` until then
- `render(page, measures)` - Show the score as MuseScore engraves it, as an image, to check layout that the text can't show: overlapping chord symbols, marker placement, system breaks, spacing. `page=N` gives a whole page (default page 1), fitted to 1568 px; `measures="5-8"` crops those bars at 25 px per staff space, with everything attached to them (chord symbols, texts, lyrics, markers such as a To Coda past the barline) and a small margin, as they stand on their systems: the systems are cut in one piece per page (what stands between them shows once, and nothing of the systems above and below), and their other bars are left blank. Bars inside a multi-measure rest can't be cropped; render their page instead. `measures` names bars as printed in the score, and so does the caption
- `ping_musescore()` - Test connection to MuseScore
- `connect_to_musescore()` - Connect to the broker and report each connected score: name, file path, unsaved changes and instance ID

## Navigation & Cursor Control
- `get_cursor_info()` - Get current cursor position and selection info
- `go_to_measure(measure)` - Select a measure on every staff and move the cursor to its first beat on staff 0. The next cursor tool (`add_note`, `add_rest`, `add_lyrics`, `set_time_signature`...) acts there; follow with `next_staff()` to write on another staff
- `go_to_beginning_of_score()` / `go_to_final_measure()` - Navigate to start/end; `go_to_final_measure` selects the last measure on every staff, as `go_to_measure` does
- `next_element()` / `prev_element()` - Move cursor element by element
- `next_staff()` / `prev_staff()` - Move between staves; at the last or first staff they fail with an error, as `next_element()` and `prev_element()` do at the end or start of the score
- `select_current_measure()` - Select the whole measure the cursor is in, on every staff (the cursor moves to its first beat on staff 0)
- `select_custom_range(start_tick, end_tick, start_staff, end_staff)` - Slicing tool to extract cross-measure, multi-staff phrasing. `end_staff` is exclusive, so staff 2 alone is `start_staff=2, end_staff=3`

Navigation results come back as LilyPond with measure, beat and staff metadata.

## Polyphony & LilyPond Integration
- **Temporal Rhythm Padding**: Voices with gaps or rests automatically receive LilyPond spacer sequences (`s4.`) to hold their mathematical place accurately.
- **Concurrent Voice Rendering**: Full 4-voice (`\voiceOne`, `\voiceTwo`, etc.) arrays correctly structured and sharded per staff for advanced Agent processing.
- **Bar markers**: every bar ends with a bar check and a `% bar N` comment, N as printed in the score, so bars are easy to compare.

## Note & Rest Creation
- `add_note(pitch, duration, advance_cursor_after_action, add_to_chord)` - Add notes with MIDI pitch. Sequential notes write a melody; set `add_to_chord=True` to stack a pitch on the current chord. Advancing moves the cursor past the whole note, also when MuseScore splits it into tied notes at a barline, and at the end of the score a measure is appended so the next note has a place.
- `add_tie(pitches)` - Tie notes of the chord at the cursor to the same pitches in the next chord. By default every pitch that is in both chords is tied; pass `pitches` to tie only some (e.g. `[60, 64]` ties C and E of C–E–G into C–E–A). The cursor then moves to the second chord, so calling it again continues a tie chain. Write both chords completely before tying: MuseScore treats tied chords as one, so a pitch added afterwards with `add_to_chord` is also added, tied, to the first chord. Fails without changing the score when no pitch can be tied. `get_score` shows ties as `~` in LilyPond and as `tieForward`/`tieBack` per note in JSON.
- `add_tied_note(duration, pitches, extra_pitches, advance_cursor_after_action)` - Write the next note or chord tied to the chord before the cursor, like `+` in MuseScore's note input. By default every pitch of the chord before is continued; `pitches` ties only some, and `extra_pitches` adds new pitches to the chord without a tie (C–E–G into C–E–A: `pitches=[60, 64], extra_pitches=[69]`). A note longer than the rest of the bar is split at the barline into tied notes.
- `add_rest(duration, advance_cursor_after_action)` - Add rests
- `add_tuplet(duration, ratio, advance_cursor_after_action)` - Add an empty tuplet (triplets, etc.); `duration` is its total length, e.g. a quarter for a triplet of eighths. By default the cursor stays on its first slot, so the following `add_note` calls fill it slot by slot; with `advance_cursor_after_action=True` it moves past the whole tuplet
- `add_lyrics(lyrics, verse)` - Add lyric syllables to consecutive notes from the cursor, one entry per note (rests are skipped). End a syllable with `-` to hyphenate it to the next one; use `"_"` for a note that holds the previous syllable (a melisma), which then gets an extender line. For example, "Glo-ri-a" sung over five notes, with "ri" held for three: `["Glo-", "ri", "_", "_", "a"]`

## Measures, Time & Tempo
- `insert_measure()` - Insert measure at current position
- `append_measure(count)` - Add measures to end of score
- `delete_selection(measure)` - Delete current selection or specific measure
- `delete_measures(start_measure, end_measure)` - Remove whole measures on every staff (later measures are renumbered; works with multi-measure rests on, and reports an error if MuseScore deleted fewer measures)
- `set_time_signature(numerator, denominator)` - Change time signature
- `set_tempo(bpm, measure)` - Add a tempo marking at the cursor or at a measure
- `undo()` - Undo last action

## Staves & Instruments
- `add_instrument(instrument_id)` - Add a staff/instrument
- `set_staff_mute(staff, mute)` - Mute or unmute a staff
- `set_instrument_sound(staff, instrument_id)` - Change a staff's sound

## Highlighting & Coloring
- `highlight_notes(start_measure, end_measure, first_staff, last_staff, drums, pitches, start_beat, end_beat, color, opacity)` - Highlighter-pen box around individual hits: as wide as the note, as tall as the whole staff (taller if the note sits above or below it). Pick notes in a chord by drum name (`drums=["crash"]`, `["kick", "snare"]`, `["hi-hat"]`, `["ride"]`, `["tom"]`) or MIDI pitch. Hits close enough to touch share one box
- `highlight_symbols(start_measure, end_measure, first_staff, last_staff, kinds, mode, color, opacity, clear)` - Time signatures, repeat barlines (with their dots) and measure-repeat signs: a pastel light-blue box around each (`mode="highlight"`) or the symbol itself recolored (`mode="color"`)
- `highlight_markings(start_measure, end_measure, first_staff, last_staff, types, color, opacity)` - Translucent box behind each dynamic (f, mf, ff) or other marking (staff text, tempo...)
- `highlight_bars(start_measure, end_measure, first_staff, last_staff, color, opacity, start_beat, end_beat)` - Full-height band over whole bars of a staff, following the bars across line breaks
- `add_label(measure, text, staff, background, border)` - Label in a colored box at a measure, e.g. "Groove x7" or "Fill"
- `set_score_title(title, subtitle, composer, lyricist)` - Change these texts in the open score without a reload, so the bridge stays connected. `undo` restores the title frame but not the score properties
- `set_score_header(title, subtitle, composer, lyricist, part_name, score_path)` - Tidy the title frame, e.g. subtitle "Drum chart" and a short part name ("Drums") instead of a long one that runs into the title
- `set_end_notes(lines, heading, score_path)` - Print notes after the last bar, e.g. how the chart differs from the original, so they end up in the PDF
- `set_song_structure(rows, heading, song, artist, score_path)` - Print the song structure (song and artist, then section, bar count, groove, fills) as a table on its own page at the end
- `add_text(measure, text, staff, beat, size, italic, bold, color, placement, kind)` - Free text with its own look; by default a small, italic, light-grey cue above the staff, e.g. the first words of each section as a reminder for the player
- `color_range(start_measure, end_measure, first_staff, last_staff, color, voices, start_beat, end_beat)` / `clear_color(...)` - Recolor the notes and rests themselves (grace notes such as flams included), or reset them to black
- `clear_highlights(start_measure, end_measure, first_staff, last_staff, kinds)` - Remove highlight boxes and bands, marking boxes and labels (note colors are reset with `clear_color`)
- `remove_annotations(start_measure, end_measure, first_staff, last_staff, kinds, contains, exact, beat)` - Remove added texts, labels, rehearsal marks, tempo markings, voltas, markers (Segno, Coda, To Coda, Fine), jumps (D.C., D.S.…), chord symbols or breaks, optionally only those containing (or equal to) a given text, e.g. the `**` marks, or only what is on one beat of each bar (`beat=3`; markers, jumps, voltas and breaks have no beat and stay)

Everything these tools add can be taken off again, so a chart can be refined step by step; the drum-chart skill lists how to undo each step.

| To mark... | Use |
|---|---|
| Single hits or notes (e.g. crashes) | `highlight_notes` |
| Time signatures, repeat signs | `highlight_symbols` |
| Dynamics and other markings | `highlight_markings` |
| Whole bars | `highlight_bars` |
| A named section | `add_label` or `add_rehearsal_mark` |
| Segno, Coda, To Coda, Fine, D.C., D.S. | `add_marker` |
| A cue or note to the player | `add_text` |
| The notes' own color | `color_range` |

`start_beat`/`end_beat` limit coloring and highlighting to part of a bar: `start_beat=3, end_beat=4` covers beats 3 and 4, and `3.5` means the "and" of beat 3. A beat follows the time signature's denominator (a quarter in 4/4, an eighth in 6/8). Highlight boxes are sized to the layout at the moment they are drawn; after big layout changes, clear them and highlight again.

## Expression Markings
- `add_slur(start_measure, end_measure, start_beat, end_beat, staff, voice)` - Slur from the note at `start_measure`/`start_beat` to the note at `end_measure`/`end_beat` (default: last note of the bar), in one staff and voice
- `add_hairpin(start_measure, end_measure, type, start_beat, end_beat, staff)` - Crescendo or diminuendo hairpin, to the end of the last note
- `add_fermata(measure, beat, kind, first_staff, last_staff, voice)` - Fermata (`normal`, `short`, `long`, `very_long`) on the note or rest there, on all staves by default; replaces one already there
- `add_dynamic(measure, dynamic, beat, first_staff, last_staff, voice)` - Dynamic (`ppp` … `fff`, `fp`, `sf`, `sfz`), with its playback volume; replaces one already there
- `remove_marks(start_measure, end_measure, kinds, first_staff, last_staff, start_beat, end_beat, voice)` - Remove slurs, hairpins, fermatas and/or dynamics starting in the range
- Articulations on any staff and voice (staccato, tenuto, accent, marcato, staccatissimo, portato…): `add_articulation(..., symbol, voices)` and `remove_articulations`

## Copying, Transposing, Checking, Spacing, Export
- `transpose(semitones, start_measure, end_measure, first_staff, last_staff, start_beat, end_beat)` - Transpose notes by semitones
- `copy_passage(start_measure, to_staff, end_measure, from_staff, from_voice, to_voice, to_measure, to_beat, semitones)` - Copy one staff/voice's notes and rests to another staff or voice (overwrites the target)
- `check_measures(start_measure, end_measure, first_staff, last_staff)` - List incomplete or too-long bars per staff and voice, and irregular bars
- `set_spacing(staff_distance, grand_staff_distance, min_system_distance, max_system_distance, vertical_justification, max_staff_spread, max_system_spread)` - Vertical spacing of staves and systems
- `export_score(path, overwrite)` - Export the open score to PDF, MP3, WAV, OGG, FLAC, MIDI, MusicXML, PNG or SVG
- Repeat signs and jumps (Segno, Coda, To Coda, Fine, D.C., D.S.): `add_marker`; system/page breaks: `add_break`

## Ornaments and Lines
- `add_chord_mark(measure, mark, beat, staff, voice, grace_pitch)` - Trill, mordent, turn, acciaccatura/appoggiatura, arpeggio, tremolo, breath, caesura, "a tempo"
- `add_line(start_measure, line, end_measure, start_beat, end_beat, staff)` - Trill line, 8va/8vb/15ma/15mb, pedal, rit./accel.
- Not possible from a plugin in MuseScore 4.7: glissandos and staff brackets/braces (add them by hand)

## Chord Symbols
- `set_chord_symbol(measure, chord, beat, staff)` - Set the chord symbol on a beat (default beat 1, staff 0): adds one, or changes the one there and returns its old name under `replaced`. MuseScore reads the name as when typed (`Bb7`, `F#m7b5`, `C/E`). On a beat that no note or rest starts on (inside a half note, say), a chord symbol already there can be changed, but a plugin can't add a new one: that is refused, with the beats that have one, and the user can add it in MuseScore by hand
- `move_chord_symbol(measure, to_measure, beat, to_beat, staff)` - Move a chord symbol, keeping its name (MuseScore can only delete and add it again, so a moved chord symbol loses any position or font set on it by hand). Chord symbols imported from MusicXML have no readable name until the score is saved, closed and opened again (saving alone is not enough; `get_score` says so); those are refused, so ask the user for the name and use `set_chord_symbol` instead. A target beat that already has a chord symbol, or that no note or rest starts on, is refused too
- Remove chord symbols with `remove_annotations(kinds=["chord_symbols"])`; `contains="G7", exact=True` removes only the G7s, `start_measure=26, end_measure=26, beat=3` only the one on beat 3 of bar 26 (also when its name is not readable)

## Element Properties
- `find_elements(kinds, start_measure, end_measure, first_staff, last_staff, beat, contains, exact)` - Find chord symbols, markers, jumps, texts, boxed labels, rehearsal marks and tempo markings (the whole score by default), each with its bar, beat, staff, text and the properties `set_properties` changes: `placement`, `align`, `fontSize` and `offset` (`[x, y]` in staff spaces, y downwards). Markers and jumps belong to the bar and have no beat
- `set_properties(... same selection ..., placement, align, font_size, offset, move_by, reset)` - Change every element `find_elements` finds with the same selection, e.g. all chord symbols of bars 9-16 one space down (`kinds=["chord_symbols"], start_measure=9, end_measure=16, move_by=[0, 1]`). `offset` replaces the offset, `move_by` adds to it, `reset` puts properties back to the style's value. When `placement` changes, MuseScore also takes the style's offset for that side, and `move_by` is added after that. Refused when nothing matches; the reply lists the elements as they are afterwards

## Layout
- `add_break(measure, kind)` - End a system (`line`, the default), page or section after a bar, as from the Breaks & spacers palette. A break of that kind the bar already has is refused. `get_score` lists breaks under `[Markings]`
- `set_measures_per_system(per_system, start_measure, end_measure, method)` - The same number of bars on every system over a range (the whole score by default). `method="locks"` (default) works as Format → Measures per system: system locks, which keep each system's bars when bars before them change. `method="breaks"` puts a system break after every N bars instead (none after the last bar of the score). Either way the range's system breaks and locks are removed first, so the result is exactly N bars a system; `per_system=0` only removes them, back to MuseScore's own layout. Page and section breaks stay. The reply's `systems` gives each system's first and last bar as laid out afterwards
- `set_measure_stretch(stretch, start_measure, end_measure)` - Make bars wider or narrower, as Format → Stretch does: 1 is MuseScore's own width, 1.5 half as wide again
- Remove breaks with `remove_annotations(kinds=["breaks"])`

## Score Style
- `get_style(keys)` - Read style settings (Format → Style) by MuseScore's internal key, e.g. `createMultiMeasureRests`; keys MuseScore doesn't have are listed under `unknown`
- `set_style(styles)` - Change style settings, given as `{key: value}`. An unknown key is refused (the settings before it stay applied), and each value is returned as MuseScore reads it back

## Batch Operations
- `processSequence(sequence)` - Execute multiple plugin commands in one call (camelCase action names, see the tool description). The first step that fails stops the sequence and is reported as an error naming the step; the steps before it stay applied

## Version requirements

MuseScore 4.7 is the minimum version; MuseScore 3 is not supported. CI runs the full test suite on MuseScore 4.7.0 and on the latest release.

On MuseScore 4.6, most tools work, but some do not: `clear_highlights` and `remove_annotations` (for voltas) find nothing to remove, and `make_part_score(in_place=True)` needs plugin functions added in 4.7.

| Feature | MuseScore |
|---|---|
| All tools | 4.7+ |
| `add_volta` | Works on 4.7.6; if no volta appears on another version, undo and use the palette: the bars are left selected |

## Examples

These show the tool calls Claude makes; in practice you just describe what you want.

### Creating a Simple Melody

```python
await go_to_beginning_of_score()

# Add notes (MIDI pitch: 60=C, 62=D, 64=E, etc.)
await add_note(60, {"numerator": 1, "denominator": 4}, True)  # Quarter note C
await add_note(64, {"numerator": 1, "denominator": 4}, True)  # Quarter note E
await add_note(67, {"numerator": 1, "denominator": 4}, True)  # Quarter note G
await add_note(72, {"numerator": 1, "denominator": 2}, True)  # Half note C

# Add lyrics to those four notes
await go_to_beginning_of_score()
await add_lyrics(["Do", "Mi", "Sol", "Do"])
```

### Batch Operations

```python
# Use sequence processing for complex operations
sequence = [
    {"action": "goToBeginningOfScore", "params": {}},
    {"action": "addNote", "params": {"pitch": 60, "duration": {"numerator": 1, "denominator": 4}, "advanceCursorAfterAction": True}},
    {"action": "addNote", "params": {"pitch": 64, "duration": {"numerator": 1, "denominator": 4}, "advanceCursorAfterAction": True}},
    {"action": "addRest", "params": {"duration": {"numerator": 1, "denominator": 4}, "advanceCursorAfterAction": True}}
]
await processSequence(sequence)
```

### Marking Up a Score

```python
await highlight_notes(start_measure=1, end_measure=94, drums=["crash"])     # every crash hit
await highlight_symbols(kinds=["repeat_barlines", "time_signatures"])       # pastel light blue
await highlight_markings(types=["Dynamic"])                                 # f, mf, ff
await color_range(start_measure=13, first_staff=19, last_staff=19,
                  start_beat=3, end_beat=4, color="#2ca02c")               # a fill on beats 3-4
await add_label(measure=6, text="Groove x7")
await clear_highlights()                                                    # remove them all again
```

## MIDI Pitch Reference

Common MIDI pitch values for reference:
- **Middle C**: 60
- **C Major Scale**: 60, 62, 64, 65, 67, 69, 71, 72
- **Chromatic**: C=60, C#=61, D=62, D#=63, E=64, F=65, F#=66, G=67, G#=68, A=69, A#=70, B=71
- **Drums (General MIDI)**: kick 36, snare 38, closed hi-hat 42, open hi-hat 46, crash 49/57, ride 51, toms 41-50

## Duration Reference

Duration format: `{"numerator": int, "denominator": int}`
- **Whole note**: `{"numerator": 1, "denominator": 1}`
- **Half note**: `{"numerator": 1, "denominator": 2}`
- **Quarter note**: `{"numerator": 1, "denominator": 4}`
- **Eighth note**: `{"numerator": 1, "denominator": 8}`
- **Dotted quarter**: `{"numerator": 3, "denominator": 8}`
