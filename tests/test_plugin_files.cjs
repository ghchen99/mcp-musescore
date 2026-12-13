const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const path = require('node:path');
const qml = fs.readFileSync(path.join(__dirname, '../musescore-mcp-websocket.qml'), 'utf8');
const functions = [...qml.matchAll(/^    function [\s\S]*?^    }/gm)].map(m => m[0]).join('\n');
let currentId = 'document-a';
let filePath = 'C:/scores/example.mscz';
let modified = true;
let modelDestroyed = 0;
let failModel = false;
const saves = [];
const writtenFiles = [];
const score = {scoreName: 'example', metaTag: () => 'Example'};
const context = vm.createContext({
  console, curScore: score,
  BridgeState: {observeScore: () => currentId},
  Qt: {createQmlObject() {
    if (failModel) throw new Error('Module unavailable');
    return {load() {}, get filePath() {return filePath;}, get fileModified() {return modified;},
      destroy() {modelDestroyed++;}};
  }},
  cmd(action) {saves.push(action); modified = false;},
  writeScore(target, destination, format) {writtenFiles.push({target, destination, format}); return true;},
});
context.root = context;
new vm.Script(functions).runInContext(context);
let info = context.getFileInfo();
assert.equal(info.path, filePath);
assert.equal(info.modified, true);
assert.equal(info.isNative, true);
assert.equal(modelDestroyed, 1);
assert(context.saveCurrentScore({expectedScoreId: 'old', expectedPath: filePath}).error);
assert(context.saveCurrentScore({expectedScoreId: currentId, expectedPath: 'C:/other.mscz'}).error);
assert.equal(saves.length, 0, 'stale document/path must not be saved');
let saved = context.saveCurrentScore({expectedScoreId: currentId, expectedPath: filePath});
assert.equal(saved.modified, false);
assert.deepEqual(saves, ['file-save']);
saved = context.saveCurrentScore({expectedScoreId: currentId, expectedPath: filePath});
assert.equal(saved.already_saved, true);
assert.equal(saves.length, 1, 'already-saved score needs no extra save command');
filePath = 'C:/import.musicxml';
assert(context.saveCurrentScore({expectedScoreId: currentId, expectedPath: filePath}).error);
filePath = null;
assert(context.saveCurrentScore({expectedScoreId: currentId, expectedPath: filePath}).error);
failModel = true;
info = context.getFileInfo();
assert.equal(info.fileInfoAvailable, false);
assert.equal(info.modified, null, 'unavailable state must never look clean');
assert(context.saveCurrentScore({expectedScoreId: currentId}).error);
failModel = false;
assert(context.writeScoreFile({expectedScoreId: 'old', path: 'C:/copy.musicxml', format: 'musicxml'}).error);
assert(context.writeScoreFile({expectedScoreId: currentId, path: 'relative.mscz', format: 'musicxml'}).error);
assert(context.writeScoreFile({expectedScoreId: currentId, path: 'C:/x.exe', format: 'exe'}).error);
assert.equal(writtenFiles.length, 0);
assert.equal(context.writeScoreFile({expectedScoreId: currentId, path: 'C:/copy.musicxml', format: 'musicxml'}).document_path_changed, false);
assert.equal(writtenFiles.length, 1);
assert.equal(writtenFiles[0].target, score);
context.writeScore = () => false;
assert(context.writeScoreFile({expectedScoreId: currentId, path: 'C:/copy.musicxml', format: 'musicxml'}).error);
console.log('Passed file-state, native-save, stale-target, and export-result checks.');
