const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const path = require('node:path');

const qml = fs.readFileSync(path.join(__dirname, '../musescore-mcp-websocket.qml'), 'utf8');
const functions = [...qml.matchAll(/^    function [\s\S]*?^    }/gm)].map(m => m[0]).join('\n');
const clone = value => JSON.parse(JSON.stringify(value));
const quarter = {numerator: 1, denominator: 4};
const chord = (start, duration, pitch, extra = {}) => ({
  start, name: 'Chord', actualDuration: {ticks: duration},
  notes: [{pitch, tpc: 14}], ...extra,
});
const rest = (start, duration, extra = {}) => ({start, name: 'Rest', actualDuration: {ticks: duration}, ...extra});

// A small notation model with real shared segment/track lookup, exact independent
// cursor positioning, and transactional rollback. It deliberately has no legacy
// rewindToTick navigation, which searches ahead in empty MuseScore voices.
function harness({lengths = [1920, 1920, 1920], nstaves = 2, initial = {}} = {}) {
  let tracks = clone(initial);
  let checkpoint;
  let activeCommand = false;
  let deferredSelection;
  const log = {starts: 0, ends: [], positions: [], writes: [], deletions: [], selections: [], selectionActiveCommands: [], commands: [], clears: 0};
  const behavior = {};
  const starts = lengths.map((_, i) => lengths.slice(0, i).reduce((a, b) => a + b, 0));
  const scoreEnd = lengths.reduce((a, b) => a + b, 0);
  const events = track => tracks[track] || [];
  const at = (track, tick) => events(track).find(event => event.start === tick);

  function segments() {
    const ticks = [...new Set([...starts, ...Object.values(tracks).flat().map(event => event.start)])].sort((a, b) => a - b);
    const all = ticks.map(tick => ({tick, elementAt(track) {return at(track, tick) || null;}}));
    all.forEach((segment, i) => {segment.next = all[i + 1] || null;});
    return all;
  }

  function replace(track, tick, duration, element) {
    const measureIndex = starts.findLastIndex(start => start <= tick);
    const start = starts[measureIndex];
    const end = start + lengths[measureIndex];
    if (!events(track).some(event => event.start >= start && event.start < end)) {
      tracks[track] = [...events(track), rest(start, end - start)];
    }
    const updated = [];
    for (const event of events(track)) {
      const eventEnd = event.start + event.actualDuration.ticks;
      if (eventEnd <= tick || event.start >= tick + duration) updated.push(event);
      else {
        if (event.start < tick) updated.push({...clone(event), actualDuration: {ticks: tick - event.start}});
        if (eventEnd > tick + duration) updated.push({...clone(event), start: tick + duration, actualDuration: {ticks: eventEnd - tick - duration}});
      }
    }
    updated.push(element);
    tracks[track] = updated.sort((a, b) => a.start - b.start);
    if (behavior.afterWrite) behavior.afterWrite(track, tick, duration);
  }

  const selection = {
    startSegment: {tick: 111}, endSegment: {tick: 222}, startStaff: 1, endStaff: 2,
    clear() {
      log.clears++;
      this.startSegment = null;
      this.endSegment = null;
      deferredSelection = null;
    },
    selectRange(start, end, staff, staffEnd) {
      log.selections.push([start, end, staff, staffEnd]);
      log.selectionActiveCommands.push(activeCommand);
      if (behavior.selectionAccepted === false) return false;
      const resolve = () => {
        this.startSegment = {tick: start};
        this.endSegment = end === scoreEnd ? null : {tick: end};
        this.startStaff = staff;
        this.endStaff = staffEnd;
        if (behavior.selection) behavior.selection(this);
      };
      // MuseScore's setRangeTicks defers segment resolution while a command is
      // active. A range requested inside startCmd is not immediately readable.
      if (activeCommand) deferredSelection = resolve;
      else resolve();
      return true;
    },
  };
  const measures = starts.map((tick, i) => ({
    tick: {ticks: tick}, ticks: {ticks: lengths[i]},
    get firstSegment() {return segments().find(segment => segment.tick >= tick);},
  }));
  measures.forEach((measure, i) => {measure.nextMeasure = measures[i + 1] || null;});

  const score = {
    nstaves, nmeasures: lengths.length, firstMeasure: measures[0], lastMeasure: measures.at(-1), selection,
    startCmd() {log.starts++; checkpoint = clone(tracks); activeCommand = true;},
    endCmd(rollback = false) {
      log.ends.push(rollback);
      if (rollback) tracks = checkpoint;
      activeCommand = false;
      if (deferredSelection && !rollback) deferredSelection();
      deferredSelection = null;
    },
    newCursor() {
      let tick = 0;
      let duration = 480;
      return {
        staffIdx: 0, voice: 0,
        set inputStateMode(value) {throw new Error('Voice tools must not sync cursors to the GUI input state');},
        rewindToTick() {throw new Error('rewindToTick is unsafe for empty voices');},
        rewindToFraction(value) {
          tick = value.numerator * 1920 / value.denominator;
          log.positions.push({staff: this.staffIdx, voice: this.voice, tick});
        },
        get tick() {return tick;},
        get segment() {return segments().find(segment => segment.tick === tick) || null;},
        get element() {
          const track = this.staffIdx * 4 + this.voice;
          const element = at(track, tick);
          if (!element) return null;
          Object.defineProperty(element, 'duration', {configurable: true, set(value) {
            const ticks = value.numerator * 1920 / value.denominator;
            replace(track, tick, ticks, rest(tick, ticks));
          }});
          return element;
        },
        setDuration(numerator, denominator) {duration = numerator * 1920 / denominator;},
        addRest() {
          const track = this.staffIdx * 4 + this.voice;
          log.writes.push({name: 'Rest', track, tick, duration});
          const nativeDuration = behavior.roundRestDuration ? behavior.roundRestDuration(duration) : duration;
          replace(track, tick, nativeDuration, rest(tick, nativeDuration));
        },
        addNote(pitch, addToChord) {
          assert.equal(addToChord, false);
          const track = this.staffIdx * 4 + this.voice;
          log.writes.push({name: 'Chord', track, tick, duration, pitch});
          replace(track, tick, duration, chord(tick, duration, pitch));
        },
        add(note) {
          const target = this.element;
          assert.equal(target.name, 'Chord');
          target.notes.push({pitch: note.pitch, tpc: 14});
          log.writes.push({name: 'ChordPitch', track: this.staffIdx * 4 + this.voice, tick, pitch: note.pitch});
          if (behavior.afterWrite) behavior.afterWrite(this.staffIdx * 4 + this.voice, tick, duration);
        },
      };
    },
  };
  selection.select = (note, add) => {selection.notes = add ? [...selection.notes, note] : [note];};
  // Tie a selected note to its pitch in the next event of its own track.
  function nativeTie(note) {
    for (const track of Object.keys(tracks)) {
      const index = events(track).findIndex(event => event.notes && event.notes.includes(note));
      if (index < 0) continue;
      const target = events(track)[index + 1].notes.find(other => other.pitch === note.pitch);
      note.tieForward = {};
      target.tieBack = {};
    }
  }
  const originalSelectionState = {startStaff: 1, endStaff: 2, startTick: 111, elements: []};
  const context = vm.createContext({
    console, curScore: score, division: 480, selectionState: clone(originalSelectionState),
    fraction: (numerator, denominator) => ({numerator, denominator}),
    Element: {NOTE: 1}, newElement: () => ({}),
    removeElement(element) {
      const entry = Object.entries(tracks).find(([, elements]) => elements.includes(element));
      assert(entry, 'Native element wrapper is stale; rescan after each deletion');
      const track = Number(entry[0]);
      log.deletions.push({track, name: element.name, start: element.start});
      if (behavior.refuseDeletion) return;
      const measureIndex = starts.findLastIndex(start => start <= element.start);
      const start = starts[measureIndex];
      const end = start + lengths[measureIndex];
      const inMeasure = event => event.start >= start && event.start < end;
      if (element.name === 'Chord') {
        tracks[track] = events(track).map(event => event === element ? rest(event.start, event.actualDuration.ticks) : event);
      } else {
        element.gap = true;
        // Native deletion can remove all remaining rests from this voice in the
        // measure. That also invalidates wrappers saved before removeElement.
        if (!behavior.retainGaps && !events(track).some(event => inMeasure(event) && event.name === 'Chord')) {
          tracks[track] = events(track).filter(event => !inMeasure(event));
        }
      }
      tracks[track] = events(track).map(event => inMeasure(event) ? clone(event) : event);
      if (behavior.afterRemove) behavior.afterRemove(track);
    },
    cmd(action) {
      log.commands.push(action);
      if (action === 'tie') {
        if (!behavior.tieNoop) behavior.tie ? behavior.tie() : selection.notes.forEach(nativeTie);
        return;
      }
      assert.match(action, /^voice-x[1-4][1-4]$/);
      if (behavior.exchangeNoop) return;
      const start = selection.startSegment.tick;
      const end = selection.endSegment ? selection.endSegment.tick : scoreEnd;
      const a = selection.startStaff * 4 + Number(action.at(-2)) - 1;
      const b = selection.startStaff * 4 + Number(action.at(-1)) - 1;
      const inRange = event => event.start >= start && event.start < end;
      const originalA = events(a);
      const originalB = events(b);
      tracks[a] = [...originalA.filter(event => !inRange(event)), ...originalB.filter(inRange)].sort((a, b) => a.start - b.start);
      tracks[b] = [...originalB.filter(event => !inRange(event)), ...originalA.filter(inRange)].sort((a, b) => a.start - b.start);
      if (behavior.afterExchange) behavior.afterExchange();
    },
  });
  context.root = context;
  new vm.Script(functions, {filename: 'qml-voice-functions.js'}).runInContext(context);
  return {context, score, log, behavior, at, events, tracks: () => clone(tracks), originalSelectionState};
}

let tests = 0;
function test(name, fn) {
  try {fn(); tests++;}
  catch (error) {throw new Error(name, {cause: error});}
}
function noteParams(overrides = {}) {
  return {staff: 0, voice: 2, measure: 1, pitch: 60, offsetTicks: 0, duration: quarter, ...overrides};
}

test('voice reads use actual measure lengths and never open an edit or move selection', () => {
  const h = harness({lengths: [480, 1440], initial: {
    0: [chord(0, 480, 72), chord(480, 1440, 74)],
    3: [chord(480, 480, 48, {notes: [{pitch: 48, tpc: 14, tieBack: {}}]})],
  }});
  const before = h.tracks();
  const selection = clone(h.score.selection);
  const result = h.context.getVoiceContent({staff: 0, voice: 4});
  assert.equal(result.success, true);
  assert.equal(result.ticksPerQuarter, 480);
  assert.equal(result.measures[0].endTick, 480);
  assert.equal(result.measures[0].elements.length, 0);
  assert.equal(result.measures[1].endTick, 1920);
  assert.equal(result.measures[1].elements[0].track, 3);
  assert.equal(result.measures[1].elements[0].isTie, true);
  assert.equal(result.measures[1].elements[0].notes[0].pitchMidi, 48);
  assert.deepEqual(h.tracks(), before);
  assert.deepEqual(clone(h.score.selection), selection);
  assert.deepEqual(clone(h.context.selectionState), h.originalSelectionState);
  assert.equal(h.log.starts, 0);
  assert.equal(h.log.positions.length, 0);
  assert.equal(h.log.clears, 0);
});

test('invalid parameters fail before any edit, cursor, or selection operation', () => {
  const cases = [
    {staff: -1}, {staff: 2}, {staff: false}, {voice: 0}, {voice: 5}, {voice: true},
    {measure: 0}, {measure: 4}, {measure: 1.5}, {offsetTicks: -1}, {offsetTicks: 1920},
    {pitch: -1}, {pitch: 128}, {pitch: '60'}, {duration: {numerator: 1, denominator: 3}},
    {duration: {numerator: 1, denominator: 256}}, {duration: {numerator: true, denominator: 4}},
    {offsetTicks: 1680, duration: quarter}, {addToChord: 1}, {offsetTicks: 1},
  ];
  for (const overrides of cases) {
    const h = harness();
    const result = h.context.writeVoiceElement(noteParams(overrides), false);
    assert(result.error, JSON.stringify(overrides));
    assert.equal(h.log.starts, 0);
    assert.equal(h.log.positions.length, 0);
    assert.deepEqual(h.tracks(), {});
  }
  for (const params of [{staff: 0, voice: 2, firstMeasure: 3, lastMeasure: 2}, {staff: 0, voice: 0}]) {
    const h = harness();
    assert(h.context.getVoiceContent(params).error);
    assert.equal(h.log.starts, 0);
  }
});

for (const voice of [2, 3, 4]) {
  test(`empty voice ${voice} can start inside a sustained other voice at an exact offset`, () => {
    const h = harness({initial: {0: [chord(1920, 1920, 76)], 4: [chord(1920, 1920, 55)]}});
    const preserved = h.tracks();
    const result = h.context.writeVoiceElement(noteParams({staff: 1, voice, measure: 2, offsetTicks: 720}), false);
    assert.equal(result.success, true, result.error);
    assert.equal(result.startTick, 2640);
    const track = 4 + voice - 1;
    assert.deepEqual(h.log.writes.map(({name, tick, duration}) => ({name, tick, duration})), [
      {name: 'Rest', tick: 1920, duration: 480},
      {name: 'Rest', tick: 2400, duration: 240},
      {name: 'Chord', tick: 2640, duration: 480},
    ]);
    assert(h.log.positions.every(position => position.staff === 1 && position.voice === voice - 1));
    assert.equal(h.at(track, 2640).notes[0].pitch, 60);
    assert.deepEqual(h.events(0), preserved[0]);
    assert.deepEqual(h.events(4), preserved[4]);
    assert.deepEqual(h.log.ends, [false]);
    assert.deepEqual(clone(h.context.selectionState), h.originalSelectionState);
    assert.equal(h.log.clears, 0);
  });
}

test('explicit rest replaces only the chosen voice at its onset', () => {
  const h = harness({initial: {0: [chord(0, 1920, 72)], 1: [chord(0, 480, 60)]}});
  const other = clone(h.events(0));
  const result = h.context.writeVoiceElement(noteParams(), true);
  assert.equal(result.success, true, result.error);
  assert.equal(h.at(1, 0).name, 'Rest');
  assert.deepEqual(h.events(0), other);
});

test('tie forwards, tie backs, tuplets and note interiors reject before startCmd', () => {
  const unsafe = [
    [chord(0, 960, 60, {notes: [{pitch: 60, tpc: 14, tieForward: {}}]}), 0],
    [chord(0, 960, 60, {notes: [{pitch: 60, tpc: 14, tieBack: {}}]}), 0],
    [chord(0, 960, 60, {tuplet: {}}), 0],
    [rest(0, 960, {tuplet: {}}), 0],
    [chord(0, 960, 60), 480],
    [chord(480, 480, 60, {notes: [{pitch: 60, tpc: 14, tieBack: {}}]}), 0],
  ];
  for (const [element, offsetTicks] of unsafe) {
    const h = harness({initial: {1: [element]}});
    const before = h.tracks();
    const duration = offsetTicks === 0 ? {numerator: 1, denominator: 2} : quarter;
    assert(h.context.writeVoiceElement(noteParams({offsetTicks, duration}), false).error);
    assert.equal(h.log.starts, 0);
    assert.deepEqual(h.tracks(), before);
  }
});

test('adding a chord pitch preserves existing notes and rejects absent, duplicate or mismatched chords', () => {
  const h = harness({initial: {1: [chord(0, 480, 60)]}});
  const result = h.context.writeVoiceElement(noteParams({pitch: 64, addToChord: true}), false);
  assert.equal(result.success, true, result.error);
  assert.deepEqual(h.at(1, 0).notes.map(note => note.pitch), [60, 64]);
  const before = h.tracks();
  for (const overrides of [{pitch: 64}, {pitch: 67, offsetTicks: 480}, {pitch: 67, duration: {numerator: 1, denominator: 2}}]) {
    assert(h.context.writeVoiceElement(noteParams({addToChord: true, ...overrides}), false).error);
  }
  assert.deepEqual(h.tracks(), before);
  assert.equal(h.log.starts, 1);
});

test('postcondition rolls back a native write that corrupts another voice', () => {
  const h = harness({initial: {0: [chord(0, 1920, 72)]}});
  const before = h.tracks();
  h.behavior.afterWrite = () => {h.at(0, 0).notes[0].pitch = 1;};
  const result = h.context.writeVoiceElement(noteParams(), false);
  assert.match(result.error, /another voice or staff/);
  assert.deepEqual(h.log.ends, [true]);
  assert.deepEqual(h.tracks(), before);
});

test('postcondition rolls back when native operation writes the wrong pitch or duration', () => {
  for (const corruption of ['pitch', 'duration']) {
    const h = harness();
    h.behavior.afterWrite = (track, tick) => {
      if (corruption === 'pitch') h.at(track, tick).notes[0].pitch = 1;
      else h.at(track, tick).actualDuration.ticks = 240;
    };
    assert(h.context.writeVoiceElement(noteParams(), false).error);
    assert.deepEqual(h.log.ends, [true]);
    assert.deepEqual(h.tracks(), {});
  }
});

test('exchange selects complete physical measures and swaps only the requested staff', () => {
  const h = harness({lengths: [480, 1440, 1920], initial: {
    0: [chord(480, 480, 72)], 4: [chord(0, 480, 55), chord(480, 480, 60), chord(1920, 480, 62)],
    7: [chord(480, 960, 48)], 5: [chord(480, 480, 67)],
  }});
  const before = h.tracks();
  const result = h.context.exchangeVoices({staff: 1, voiceA: 4, voiceB: 1, firstMeasure: 2, lastMeasure: 2});
  assert.equal(result.success, true, result.error);
  assert.deepEqual(h.log.selections, [[480, 1920, 1, 2]]);
  assert.deepEqual(h.log.selectionActiveCommands, [false], 'range must resolve before startCmd');
  assert.equal(h.log.starts, 1, 'only the actual voice exchange is transactional');
  assert.deepEqual(h.log.commands, ['voice-x14']);
  assert.equal(h.at(4, 480).notes[0].pitch, 48);
  assert.equal(h.at(7, 480).notes[0].pitch, 60);
  assert.deepEqual(h.events(0), before[0]);
  assert.deepEqual(h.events(5), before[5]);
  assert.equal(h.at(4, 0).notes[0].pitch, 55);
  assert.equal(h.at(4, 1920).notes[0].pitch, 62);
});

test('exchange accepts a null endSegment at actual score end', () => {
  const h = harness({initial: {0: [chord(3840, 480, 60)], 1: [chord(3840, 480, 48)]}});
  const result = h.context.exchangeVoices({staff: 0, voiceA: 1, voiceB: 2, firstMeasure: 3});
  assert.equal(result.success, true, result.error);
  assert.equal(h.at(0, 3840).notes[0].pitch, 48);
  assert.equal(h.at(1, 3840).notes[0].pitch, 60);
});

test('rejected or widened range cannot issue exchange commands', () => {
  const corruptions = [
    selection => {selection.startSegment.tick = 0;},
    selection => {selection.endSegment.tick += 1920;},
    selection => {selection.startStaff = 1;},
    selection => {selection.endStaff = 2;},
    selection => {selection.endSegment = null;},
  ];
  for (const mutate of corruptions) {
    const h = harness({initial: {
      0: [chord(1920, 480, 60), chord(3840, 480, 62)],
      1: [chord(1920, 480, 48), chord(3840, 480, 50)],
    }});
    const before = h.tracks();
    h.behavior.selection = mutate;
    assert(h.context.exchangeVoices({staff: 0, voiceA: 1, voiceB: 2, firstMeasure: 2, lastMeasure: 2}).error);
    assert.equal(h.log.commands.length, 0);
    assert.equal(h.log.starts, 0, 'invalid selection is rejected before any edit transaction');
    assert.deepEqual(h.log.ends, []);
    assert.deepEqual(h.tracks(), before);
  }
  const h = harness();
  h.behavior.selectionAccepted = false;
  assert(h.context.exchangeVoices({staff: 0, voiceA: 1, voiceB: 2}).error);
  assert.equal(h.log.commands.length, 0);
  assert.equal(h.log.starts, 0);
  assert.deepEqual(h.log.ends, []);
});

test('unsupported native exchange and collateral mutation roll back', () => {
  for (const noop of [true, false]) {
    const h = harness({initial: {0: [chord(0, 480, 60)], 1: [chord(0, 480, 48)], 2: [chord(0, 480, 67)]}});
    const before = h.tracks();
    if (noop) h.behavior.exchangeNoop = true;
    else h.behavior.afterExchange = () => {h.at(2, 0).notes[0].pitch = 1;};
    assert(h.context.exchangeVoices({staff: 0, voiceA: 1, voiceB: 2}).error);
    assert.deepEqual(h.log.ends, [true]);
    assert.deepEqual(h.tracks(), before);
  }
});

test('exchange from an extracted part is rejected before changing its selection', () => {
  const h = harness();
  h.score.excerpts = [{partScore: {is: score => score === h.score}}];
  const result = h.context.exchangeVoices({staff: 0, voiceA: 1, voiceB: 2});
  assert.match(result.error, /full score/);
  assert.equal(h.log.starts, 0);
  assert.equal(h.log.clears, 0);
  assert.equal(h.log.commands.length, 0);
});

test('native filling of empty voice one with rests is normalized after exchange', () => {
  const h = harness({lengths: [1920], initial: {0: [chord(0, 480, 60)]}});
  h.behavior.afterExchange = () => {h.events(0).push(rest(0, 1920));};
  const result = h.context.exchangeVoices({staff: 0, voiceA: 1, voiceB: 2});
  assert.equal(result.success, true, result.error);
  assert.equal(h.at(0, 0).name, 'Rest');
  assert.equal(h.at(1, 0).notes[0].pitch, 60);
  assert.deepEqual(h.log.ends, [false]);
});

test('create fills only empty bars and preserves occupied tied or tuplet bars', () => {
  const h = harness({initial: {
    0: [chord(0, 1920, 72), chord(1920, 1920, 74), chord(3840, 1920, 76)],
    3: [chord(0, 960, 60, {notes: [{pitch: 60, tpc: 14, tieForward: {}}]}),
        chord(3840, 480, 62, {tuplet: {}})],
  }});
  const before = h.tracks();
  const result = h.context.changeVoiceContents({staff: 0, voice: 4}, false);
  assert.equal(result.success, true, result.error);
  assert.equal(result.fixedVoiceSlots, 4);
  assert.deepEqual(clone(result.changedMeasures), [2]);
  assert.deepEqual(clone(result.skippedMeasures), [1, 3]);
  assert.deepEqual(h.events(0), before[0]);
  assert.deepEqual(h.at(3, 0), before[3][0]);
  assert.deepEqual(h.at(3, 3840), before[3][1]);
  assert.equal(h.at(3, 1920).name, 'Rest');
  assert.equal(h.at(3, 1920).actualDuration.ticks, 1920);
  assert.equal(h.log.writes.length, 1);
  const repeat = h.context.changeVoiceContents({staff: 0, voice: 4}, false);
  assert.deepEqual(clone(repeat.changedMeasures), []);
  assert.deepEqual(clone(repeat.skippedMeasures), [1, 2, 3]);
  assert.equal(h.log.starts, 1, 'occupied measures require no further edit');
  assert.equal(h.log.clears, 0);
});

test('voice lifecycle rejects invalid slot and range before a native edit', () => {
  for (const clear of [true, false]) {
    for (const params of [{staff: 0, voice: 5}, {staff: -1, voice: 2},
                           {staff: 0, voice: true}, {staff: 0, voice: 2, firstMeasure: 3, lastMeasure: 1}]) {
      const h = harness();
      assert(h.context.changeVoiceContents(params, clear).error);
      assert.equal(h.log.starts, 0);
      assert.equal(h.log.deletions.length, 0);
      assert.equal(h.log.writes.length, 0);
    }
  }
});

for (const voice of [2, 3, 4]) {
  test(`clear voice ${voice} rescans wrappers and deletes only the requested measures`, () => {
    const track = voice - 1;
    const h = harness({initial: {
      0: [chord(1920, 1920, 76)],
      [track]: [chord(0, 480, 60), chord(1920, 480, 62), rest(2400, 480),
                chord(2880, 480, 64), rest(3360, 480), chord(3840, 480, 65)],
      4: [chord(1920, 1920, 48)],
    }});
    const before = h.tracks();
    const result = h.context.changeVoiceContents({staff: 0, voice, firstMeasure: 2, lastMeasure: 2}, true);
    assert.equal(result.success, true, result.error);
    assert.deepEqual(clone(result.changedMeasures), [2]);
    assert.deepEqual(h.events(track), [before[track][0], before[track].at(-1)]);
    assert.deepEqual(h.events(0), before[0]);
    assert.deepEqual(h.events(4), before[4]);
    assert.deepEqual(h.log.deletions.map(item => item.name), ['Chord', 'Chord', 'Rest']);
    assert.deepEqual(h.log.ends, [false]);
    assert.equal(h.log.clears, 0);
    const repeat = h.context.changeVoiceContents({staff: 0, voice, firstMeasure: 2, lastMeasure: 2}, true);
    assert.deepEqual(clone(repeat.changedMeasures), []);
    assert.equal(h.log.starts, 1);
  });
}

test('clear voice one retains complete measure rests while preserving other voices', () => {
  const h = harness({lengths: [480, 1440], initial: {
    0: [chord(0, 480, 60), rest(480, 1440)], 1: [chord(0, 480, 48)],
  }});
  const other = clone(h.events(1));
  const result = h.context.changeVoiceContents({staff: 0, voice: 1}, true);
  assert.equal(result.success, true, result.error);
  assert.deepEqual(clone(result.changedMeasures), [1]);
  assert.deepEqual(clone(result.skippedMeasures), [2]);
  assert.equal(h.at(0, 0).name, 'Rest');
  assert.equal(h.at(0, 0).actualDuration.ticks, 480);
  assert.equal(h.at(0, 480).actualDuration.ticks, 1440);
  assert.deepEqual(h.events(1), other);
  assert.equal(h.log.deletions.length, 0);
});

test('create uses native duration adjustment for an odd-meter whole-measure rest', () => {
  const h = harness({lengths: [1200]});
  h.behavior.roundRestDuration = () => 960;
  const result = h.context.changeVoiceContents({staff: 0, voice: 2}, false);
  assert.equal(result.success, true, result.error);
  assert.equal(h.events(1).length, 1);
  assert.equal(h.at(1, 0).actualDuration.ticks, 1200);
  assert.deepEqual(h.log.ends, [false]);
});

test('clear preflights the whole range so later ties or tuplets never leave an earlier partial edit', () => {
  for (const element of [chord(1920, 480, 62, {notes: [{pitch: 62, tpc: 14, tieForward: {}}]}),
                         chord(1920, 480, 62, {notes: [{pitch: 62, tpc: 14, tieBack: {}}]}),
                         chord(1920, 480, 62, {tuplet: {}}), rest(1920, 480, {tuplet: {}})]) {
    const h = harness({initial: {1: [chord(0, 480, 60), element]}});
    const before = h.tracks();
    assert.match(h.context.changeVoiceContents({staff: 0, voice: 2}, true).error, /tied notes or tuplets/);
    assert.equal(h.log.starts, 0);
    assert.equal(h.log.deletions.length, 0);
    assert.deepEqual(h.tracks(), before);
  }
});

test('failed native deletion and remaining native gaps roll back the whole clear', () => {
  for (const behavior of ['refuseDeletion', 'retainGaps']) {
    const h = harness({initial: {1: [chord(0, 480, 60), rest(480, 1440)]}});
    const before = h.tracks();
    h.behavior[behavior] = true;
    assert.match(h.context.changeVoiceContents({staff: 0, voice: 2}, true).error, /could not fully clear/);
    assert.deepEqual(h.log.ends, [true]);
    assert.deepEqual(h.tracks(), before);
    assert(h.log.deletions.length <= 14, 'failure is bounded instead of looping forever');
  }
});

test('lifecycle rolls back if native creation or deletion damages another voice', () => {
  for (const clear of [true, false]) {
    const h = harness({initial: {0: [chord(0, 1920, 72)], ...(clear ? {1: [chord(0, 480, 60)]} : {})}});
    const before = h.tracks();
    const corrupt = () => {h.at(0, 0).notes[0].pitch = 1;};
    if (clear) h.behavior.afterRemove = corrupt;
    else h.behavior.afterWrite = corrupt;
    assert.match(h.context.changeVoiceContents({staff: 0, voice: 2, lastMeasure: 1}, clear).error, /Another voice or staff/);
    assert.deepEqual(h.log.ends, [true]);
    assert.deepEqual(h.tracks(), before);
  }
});

test('measure-repeat signs are refused, not left behind', () => {
  const duration = {numerator: 1, denominator: 4};
  for (const edit of [
    h => h.context.clearVoiceRange(noteParams({voice: 1})),
    h => h.context.writeVoiceElement(noteParams({voice: 1}), false),
    h => h.context.writeVoiceNotes({staff: 0, voice: 1, events: [{measure: 1, duration, notes: [{pitch: 60}]}]}),
  ]) {
    const h = harness({initial: {0: [{start: 0, name: 'MeasureRepeat', subtype: 1, actualDuration: {ticks: 1920}}]}});
    const before = h.tracks();
    assert.match(edit(h).error, /measure-repeat/);
    assert.equal(h.log.starts, 0);
    assert.deepEqual(h.tracks(), before);
  }
});

test('note lengths split into values that can be tied', () => {
  const {context} = harness();
  for (const ticks of [15, 480, 720, 1680, 1800, 1860, 1920]) assert(context.notatableTicks(ticks), String(ticks));
  for (const ticks of [7, 600, 1080, 1200]) assert(!context.notatableTicks(ticks), String(ticks));
  assert.deepEqual(clone(context.notatablePieces(0, 1200)), [960, 240]);
  assert.deepEqual(clone(context.notatablePieces(240, 1200)), [240, 960]);
});

test('a batch that goes wrong in MuseScore is rolled back whole', () => {
  const h = harness({initial: {0: [chord(0, 1920, 72)], 1: [chord(0, 1920, 60)]}});
  const before = h.tracks();
  const events = [0, 960].map(offsetTicks => ({measure: 1, offsetTicks, duration: {numerator: 1, denominator: 2}, notes: [{pitch: 62}]}));
  h.behavior.afterWrite = (track, tick) => {if (tick === 960) h.at(0, 0).notes[0].pitch = 1;};
  assert.match(h.context.writeVoiceNotes({staff: 0, voice: 2, events}).error, /another voice/);
  assert.deepEqual(h.log.ends, [true]);
  assert.deepEqual(h.tracks(), before);
});

const tieParams = (overrides = {}) => ({staff: 0, voice: 2, measure: 1, offsetTicks: 960, ...overrides});
const notes = (...pitches) => ({notes: pitches.map(pitch => ({pitch, tpc: 14}))});
const tieScore = () => harness({initial: {
  0: [chord(0, 1920, 64), chord(1920, 1920, 64)],
  1: [chord(0, 960, 60), chord(960, 960, 0, notes(60, 64, 67)), chord(1920, 960, 0, notes(60, 64, 69)), rest(2880, 960)],
}});

test('a voice tie crosses the barline, stays in its voice and is one edit', () => {
  const h = tieScore();
  const other = clone(h.events(0));
  const result = h.context.addVoiceTie(tieParams());
  assert.equal(result.success, true, result.error);
  assert.deepEqual(clone(result.tiedPitches), [60, 64]);
  assert.deepEqual(clone(result.skippedPitches), [67]);
  assert.deepEqual([result.nextMeasure, result.nextOffsetTicks], [2, 0]);
  assert.deepEqual(h.at(1, 960).notes.map(note => !!note.tieForward), [true, true, false]);
  assert.deepEqual(h.at(1, 1920).notes.map(note => !!note.tieBack), [true, true, false]);
  assert.deepEqual(h.events(0), other);
  assert.deepEqual(h.log.ends, [false]);
  const again = h.context.addVoiceTie(tieParams());
  assert.deepEqual(clone(again.alreadyTied), [60, 64]);
  assert.deepEqual(h.log.commands, ['tie']);
});

test('a voice tie can be limited to given pitches', () => {
  const h = tieScore();
  const result = h.context.addVoiceTie(tieParams({pitches: [64, 67]}));
  assert.deepEqual(clone(result.tiedPitches), [64]);
  assert.deepEqual(clone(result.skippedPitches), [67]);
  assert.deepEqual(h.at(1, 960).notes.map(note => !!note.tieForward), [false, true, false]);
});

test('impossible voice ties never reach the native tie command', () => {
  for (const overrides of [
    {pitches: [67]}, {pitches: []}, {pitches: [128]}, {pitches: 60}, {offsetTicks: 480}, {offsetTicks: 1920},
    {voice: 3}, {voice: 0}, {staff: 2}, {measure: 0}, {measure: 4}, {measure: 2, offsetTicks: 0}, {measure: 2},
  ]) {
    const h = tieScore();
    const before = h.tracks();
    assert(h.context.addVoiceTie(tieParams(overrides)).error, JSON.stringify(overrides));
    assert.deepEqual(h.log.commands, []);
    assert.deepEqual(h.tracks(), before);
  }
});

test('a gap before the next chord or a tie to another note is rejected', () => {
  const gap = harness({initial: {1: [chord(0, 480, 60), chord(960, 480, 60)]}});
  assert.match(gap.context.addVoiceTie(tieParams({offsetTicks: 0})).error, /directly follows/);
  const elsewhere = tieScore();
  elsewhere.at(1, 960).notes[0].tieForward = {};
  assert.match(elsewhere.context.addVoiceTie(tieParams()).error, /different note/);
  assert.equal(elsewhere.log.starts, 0);
});

test('a native tie that does nothing, misses the voice or changes music is rolled back', () => {
  const corruptions = [
    h => {h.behavior.tieNoop = true;},
    h => {h.behavior.tie = () => {h.at(1, 960).notes.forEach(note => {note.tieForward = {};});};},
    h => {h.behavior.tie = () => {
      for (const i of [0, 1]) {h.at(1, 960).notes[i].tieForward = {}; h.at(1, 1920).notes[i].tieBack = {};}
      h.at(1, 1920).actualDuration.ticks = 480;
    };},
    h => {h.behavior.tie = () => {
      for (const i of [0, 1]) {h.at(1, 960).notes[i].tieForward = {}; h.at(1, 1920).notes[i].tieBack = {};}
      h.at(0, 1920).notes[0].tieBack = {};
    };},
  ];
  for (const corrupt of corruptions) {
    const h = tieScore();
    const before = h.tracks();
    corrupt(h);
    assert(h.context.addVoiceTie(tieParams()).error);
    assert.deepEqual(h.log.ends, [true]);
    assert.deepEqual(h.tracks(), before);
  }
});

console.log(`Passed ${tests} QML voice scenarios: read isolation, validation, exact empty-voice positioning, rest splitting, tie/tuplet guards, chord addition, transaction rollback, bounded exchanges, and voice lifecycle.`);
