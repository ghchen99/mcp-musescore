const fs = require('node:fs');
const vm = require('node:vm');
const assert = require('node:assert/strict');
const path = require('node:path');

const pluginDir = path.resolve(__dirname, '..');
const qml = fs.readFileSync(path.join(pluginDir, 'musescore-mcp-websocket.qml'), 'utf8');
const dockQml = fs.readFileSync(path.join(pluginDir, 'mcp-dock-panel.qml'), 'utf8');
const stateSource = fs.readFileSync(path.join(pluginDir, 'MuseScoreBridgeState.js'), 'utf8').replace(/^\.pragma library\r?\n/, '');
const functions = [...qml.matchAll(/^    function [\s\S]*?^    }/gm)].map(match => match[0]).join('\n');
new vm.Script(functions, {filename: 'qml-functions.js'});
const state = vm.createContext({Date, Math});
new vm.Script(stateSource, {filename: 'MuseScoreBridgeState.js'}).runInContext(state);

function score(pointer, name = 'Untitled') {
    return {pointer, scoreName: name, title: '', nmeasures: 32, nstaves: 2,
        metaTag() { return ''; }, is(other) { return other.pointer === pointer; }};
}
const first = state.observeScore(score(1));
assert.equal(state.observeScore(score(1)), first, 'fresh wrappers retain the same score ID');
assert.notEqual(state.observeScore(score(2)), first, 'another score gets another ID');
assert.equal(state.observeScore(null), null);
const afterClose = state.observeScore(score(1));
assert.notEqual(afterClose, first, 'reopened score is a new target');

const sent = [];
const closed = [];
const requests = [];
const callbacks = [];
let opens = 0;
let uiLocale = {name: 'en_US', uiLanguages: ['zh-Hans-CN', 'en-US']};
function timer() { return {running: false, start() {this.running = true;}, stop() {this.running = false;}}; }
function Request() { requests.push(this); this.readyState = 0; }
Request.DONE = 4;
Request.prototype.open = function(method, url) { this.url = url; };
Request.prototype.send = function() {};
Request.prototype.abort = function() { this.aborted = true; this.readyState = 4; this.onreadystatechange(); };
const context = vm.createContext({
    console, Date, Math, JSON, XMLHttpRequest: Request, BridgeState: state,
    Qt: {locale: () => uiLocale},
    bridgeRunning: true, registrationConfirmed: false, connectionAttempts: 0, socketId: -1, socketConnecting: false, connectionGeneration: 0,
    connectingSince: 0, lastReplyAt: 0, healthRequest: null, observedScoreId: '',
    curScore: score(1, 'present'), selectionState: {}, bridgeTimer: timer(), healthTimeout: timer(),
    api: {websocket: {
        open(url, connected) { opens++; callbacks.push(connected); assert.equal(url, 'ws://127.0.0.1:8766/plugin'); },
        onMessage(id, callback) { context.messageCallback = callback; },
        send(id, text) { sent.push(JSON.parse(text)); },
        close(id) { closed.push(id); }
    }}
});
context.root = context;
new vm.Script(functions).runInContext(context);
let executions = 0;
context.processCommand = () => { executions++; return 'pong'; };
context.pollBridge();
assert.equal(opens, 1);
callbacks[0](1001);
assert.equal(sent[0].type, 'register');
assert.equal(sent[0].score.name, 'present');
assert.equal(sent[0].score.title, '');
assert.equal(sent[0].score.path, null);
assert.match(context.connectionStatusText(), /注册/);
context.messageCallback(JSON.stringify({type: 'registered', instanceId: state.instanceId}));
assert.match(context.connectionStatusText(), /已连接/);

// The panel follows the first interface language, not the region format
for (const [locale, chinese] of [
    [{name: 'en_US', uiLanguages: ['zh-Hans-CN', 'en-US']}, true],
    [{name: 'zh_CN', uiLanguages: ['en-CN', 'zh-Hans-CN']}, false],
    [{name: 'zh_TW', uiLanguages: ['zh']}, true],
    [{name: 'zh_CN', uiLanguages: []}, true],
    [{name: 'zh_CN'}, true],
    [{name: 'nl_BE', uiLanguages: ['nl-BE']}, false],
    [{name: 'C', uiLanguages: []}, false],
]) {
    uiLocale = locale;
    assert.equal(context.panelText('中文', 'English'), chinese ? '中文' : 'English', JSON.stringify(locale));
}
uiLocale = {name: 'en_US', uiLanguages: ['en-US']};
assert.equal(context.connectionStatusText(), 'Connected to this score');
for (const [line, text] of dockQml.matchAll(/^.*"([^"]*[\u4e00-\u9fff][^"]*)".*$/gm)) {
    assert.match(line, /dockPanel\.localized\(/, `panel text without a translation: ${text}`);
}

const id = sent[0].score.scoreId;
context.processBrokerMessage(JSON.stringify({type: 'command', id: 'stale', command: {action: 'ping', expectedScoreId: 'old'}}));
assert.equal(executions, 0, 'stale target must not execute');
assert.equal(sent.at(-1).result.code, 'score_changed');
context.processBrokerMessage(JSON.stringify({type: 'command', id: 'valid', command: {action: 'ping', expectedScoreId: id}}));
assert.equal(executions, 1);
assert.equal(sent.at(-1).result.result, 'pong');
context.lastReplyAt = Date.now() - 20000;
context.pollBridge();
assert.deepEqual(closed, [1001]);
assert.equal(context.registrationConfirmed, false);
assert.equal(executions, 1, 'reconnect must not replay commands');
context.shutdown();
assert.equal(context.bridgeTimer.running, false);
assert.equal(context.healthRequest, null);
callbacks[0](1002);
assert.equal(closed.at(-1), 1002, 'late callbacks are closed after shutdown');
assert(!qml.includes('websocketserver'), 'legacy listening socket removed');
assert.doesNotMatch(qml, /^\s*pluginType\s*:/m, 'both legacy dock and dialog create forms in 4.7.8');
assert.doesNotMatch(dockQml, /MuseScore/, 'component must not be scanned as another plugin');
assert.match(dockQml, /location:\s*Dock\.Location\.Left/);
assert.match(dockQml, /onClicked: dockPanel.controller.startBridge\(/);
assert.match(dockQml, /onClicked: dockPanel.controller.restartBridge\(/);
assert.match(dockQml, /onClicked: dockPanel.controller.shutdown\(/);

function panel(properties) {
    return {location: 1, groupName: 'vertical', floating: false, open: false, ...properties,
        isOpen() { return this.open; }, close() { this.open = false; }};
}
const palettes = panel({objectName: 'Palettes'});
const layout = panel({objectName: 'Layout', open: true});
let paletteToggles = 0;
const page = {objectName: 'Notation', pageModel: {palettesPanelName: () => 'Palettes'}, panels: [palettes, layout]};
const later = [];
const initialOpens = opens;
const panelName = qml.match(/pluginPanelObjectName: "([^"]+)"/)[1];
Object.assign(context, {
    pluginPanelObjectName: panelName, pluginDockPanel: null,
    ui: {rootItem: {children: [{objectName: 'WindowContent', pages: [page]}]}},
    Component: {Ready: 1},
    Qt: {
        locale: () => uiLocale,
        callLater: callback => later.push(callback),
        createComponent(file) {
            assert.equal(file, 'mcp-dock-panel.qml');
            return {status: 1, createObject(parent, args) { assert.equal(parent, page); return panel(args); }};
        }
    },
    cmd(action) {
        assert.equal(action, 'toggle-palettes');
        const target = page.panels.find(p => p.objectName === 'Palettes');
        if (target === palettes) paletteToggles++;
        else assert(palettes.isOpen() || layout.isOpen(), 'a native left-side tab must be available');
        target.open = !target.open;
    }
});
const run = new vm.Script(qml.match(/^    onRun: \{([\s\S]*?)^    \}/m)[1]);
run.runInContext(context);
assert.equal(page.panels.length, 2, 'Home defers registration of the native dock actions');
assert.equal(later.length, 1);
later.shift()();
const dock = page.panels[2];
assert.equal(dock.title, 'MCP');
assert.equal(paletteToggles, 0, 'join Layout without showing hidden Palettes');
assert(layout.isOpen());
const initialController = dock.controller;
assert(dock.isOpen());
assert.equal(dock.objectName, panelName);
assert.equal(palettes.objectName, 'Palettes');
assert.equal(palettes.isOpen(), false);
assert.equal(opens, initialOpens, 'opening a score must not connect');
dock.controller.startBridge('dock start button');
assert.equal(opens, initialOpens + 1);
dock.close();
assert(context.bridgeRunning, 'hiding the dock leaves the bridge running');
const secondInvocation = vm.createContext({
    console, ui: context.ui, Qt: context.Qt, curScore: context.curScore, BridgeState: state,
    cmd: context.cmd, pluginPanelObjectName: panelName, pluginDockPanel: null
});
secondInvocation.root = secondInvocation;
new vm.Script(functions).runInContext(secondInvocation);
palettes.open = true;
run.runInContext(secondInvocation);
later.shift()();
assert.equal(page.panels.length, 3);
assert.equal(dock.controller, initialController);
assert(dock.isOpen() && palettes.isOpen());
assert.equal(opens, initialOpens + 1, 'the menu must reuse the current connection');
dock.controller.shutdown();
assert.equal(context.bridgeRunning, false);
palettes.close();
layout.close();
assert(context.showPluginDock(page));
assert.equal(paletteToggles, 1, 'bootstrap the left bar only if hidden');
assert(dock.isOpen() && !palettes.isOpen() && !layout.isOpen());
const toggle = context.cmd;
context.cmd = action => {
    if (palettes.isOpen()) throw new Error('dispatch failed');
    toggle(action);
};
assert.throws(() => context.showPluginDock(page), /dispatch failed/);
assert.equal(palettes.objectName, 'Palettes');
assert.equal(palettes.isOpen(), false);
assert.equal(dock.objectName, panelName);
assert.equal(state.autoConnect, false, 'connecting without a click is opt-in');
state.autoConnect = true;
const beforeAuto = opens;
context.startBridgeIfConfigured();
assert.equal(opens, beforeAuto + 1);
context.startBridgeIfConfigured();
assert.equal(opens, beforeAuto + 1, 'a running connection is kept');
context.shutdown();
state.autoConnect = false;
console.log(`Parsed ${qml.match(/^    function /gm).length} QML functions. Passed dock bridge identity, routing, timeout, shutdown, and no-replay checks.`);
