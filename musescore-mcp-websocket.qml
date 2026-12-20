import QtQuick 2.9
import MuseScore 3.0
import "MuseScoreBridgeState.js" as BridgeState

MuseScore {
    id: root
    title: "MuseScore MCP (multi-score)"
    description: "Show the MCP tab beside Properties, Layout and Palettes to control the bridge."
    version: "3.4"
    requiresScore: true

    readonly property string pluginPanelObjectName: "MuseScoreMcpDockPanel"
    property var pluginDockPanel: null

    property bool bridgeRunning: false
    property bool registrationConfirmed: false
    property int connectionAttempts: 0
    property int socketId: -1
    property bool socketConnecting: false
    property int connectionGeneration: 0
    property double connectingSince: 0
    property double lastReplyAt: 0
    property var healthRequest: null
    property string observedScoreId: ""
    property var selectionState: ({
        startStaff: 0,
        endStaff: 1,
        startTick: 0,
        elements: []
    })

    // ========================================
    // WEBSOCKET & MESSAGE PROCESSING
    // ========================================

    Timer {
        id: bridgeTimer
        interval: 5000
        repeat: true
        onTriggered: root.pollBridge()
    }

    Timer {
        id: healthTimeout
        interval: 3000
        repeat: false
        onTriggered: root.abortHealthRequest()
    }

    function scoreMetadata() {
        var score = curScore;
        var scoreId = BridgeState.observeScore(score);
        if (observedScoreId !== (scoreId || "")) {
            observedScoreId = scoreId || "";
            // Clear only our cache; starting/reconnecting never changes selection.
            selectionState = {startStaff: 0, endStaff: 1, startTick: 0, elements: []};
        }
        if (!score) return null;
        return {
            scoreId: scoreId,
            name: score.scoreName || "",
            title: score.metaTag("workTitle") || score.title || "",
            // MuseScore 4.7's public Score QML API does not expose a file path.
            // File metadata is queried lazily by getFileInfo; startup must not
            // instantiate AppShell helpers before the broker connection opens.
            path: null,
            numMeasures: score.nmeasures,
            nstaves: score.nstaves
        };
    }

    // A score may still be initializing while the plugin is launched. Keep
    // that transient state from aborting the WebSocket callback before the
    // broker receives the registration packet.
    function safeScoreMetadata() {
        try { return scoreMetadata(); }
        catch (e) { console.log("MuseScore MCP score metadata unavailable: " + e.toString()); return null; }
    }

    // The MCP panel is in Chinese when that is the first interface language,
    // and in English otherwise. Locale.name is only the fallback: on macOS it
    // follows the region format, not the language.
    function panelText(chinese, english) {
        var locale = Qt.locale();
        var languages = locale.uiLanguages;
        var language = languages && languages.length ? languages[0] : locale.name;
        return /^zh\b|^zh_/i.test(language) ? chinese : english;
    }

    function connectionStatusText() {
        if (!bridgeRunning) return panelText("桥接已停止", "Bridge stopped");
        if (registrationConfirmed) {
            return observedScoreId ? panelText("已连接当前乐谱", "Connected to this score")
                                   : panelText("已连接，等待打开乐谱", "Connected, waiting for a score");
        }
        if (socketId >= 0) return panelText("正在注册桥接…", "Registering the bridge…");
        if (socketConnecting) return panelText("正在连接本地服务…", "Connecting to the local broker…");
        return panelText("正在等待本地服务响应…", "Waiting for the local broker…");
    }

    function sendPacket(packet) {
        if (!bridgeRunning || socketId < 0) return;
        api.websocket.send(socketId, JSON.stringify(packet));
    }

    function abortHealthRequest() {
        healthTimeout.stop();
        var request = healthRequest;
        healthRequest = null;
        if (request) {
            try { request.abort(); } catch (e) {}
        }
    }

    function disconnectSocket() {
        // Invalidates late connection and message callbacks before closing.
        connectionGeneration += 1;
        var previousId = socketId;
        registrationConfirmed = false;
        socketId = -1;
        socketConnecting = false;
        lastReplyAt = 0;
        if (previousId >= 0) {
            try { api.websocket.close(previousId); } catch (e) {}
        }
    }

    function startBridge(reason) {
        console.log("MuseScore MCP startup: " + reason + ", running=" + bridgeRunning);
        if (bridgeRunning) return;
        if (BridgeState.activeBridge && BridgeState.activeBridge !== root) {
            try { BridgeState.activeBridge.shutdown(); }
            catch (e) { console.log("MuseScore MCP previous bridge cleanup: " + e.toString()); }
        }
        BridgeState.activeBridge = root;
        bridgeRunning = true;
        connectionAttempts = 0;
        bridgeTimer.start();
        // Read score metadata only after the socket has connected. Startup
        // should not depend on a just-opened score's native API being ready.
        openBroker();
    }

    function restartBridge() {
        shutdown();
        startBridge("dock reconnect button");
    }

    function findUiChild(item, objectName) {
        if (!item || !item.children) return null;
        var children = item.children;
        for (var i = 0; i < children.length; ++i) {
            if (children[i].objectName === objectName) return children[i];
            var nested = findUiChild(children[i], objectName);
            if (nested) return nested;
        }
        return null;
    }

    function addPluginToDock() {
        if (typeof ui === "undefined" || !ui.rootItem) {
            console.log("MuseScore MCP: MuseScore UI root is unavailable");
            return false;
        }

        var windowContent = findUiChild(ui.rootItem, "WindowContent");
        var notationPage = null;
        if (windowContent && windowContent.pages) {
            for (var i = 0; i < windowContent.pages.length; ++i) {
                if (windowContent.pages[i].objectName === "Notation") {
                    notationPage = windowContent.pages[i];
                    break;
                }
            }
        }
        if (!notationPage || !notationPage.panels) {
            console.log("MuseScore MCP: notation dock page is unavailable");
            return false;
        }

        for (var p = 0; p < notationPage.panels.length; ++p) {
            if (notationPage.panels[p].objectName === pluginPanelObjectName) {
                pluginDockPanel = notationPage.panels[p];
                if (!pluginDockPanel.controller) pluginDockPanel.controller = root;
                return showPluginDock(notationPage);
            }
        }

        var component = Qt.createComponent("mcp-dock-panel.qml");
        if (component.status !== Component.Ready) {
            console.log("MuseScore MCP: failed to load dock panel: " + component.errorString());
            return false;
        }
        pluginDockPanel = component.createObject(notationPage, {
            page: notationPage,
            title: "MCP",
            controller: root,
            objectName: pluginPanelObjectName
        });
        if (!pluginDockPanel) {
            console.warn("MuseScore MCP: failed to create dock panel: " + component.errorString());
            return false;
        }
        notationPage.panels.push(pluginDockPanel);
        return showPluginDock(notationPage);
    }

    function showPluginDock(notationPage) {
        // MuseScore 4.7 groups tabs by location and groupName. Use the native
        // Palettes action to reach setDockOpen(name), which is private to C++.
        var palettes = null;
        var palettesName = notationPage.pageModel.palettesPanelName();
        var hasDestination = false;
        for (var i = 0; i < notationPage.panels.length; ++i) {
            var panel = notationPage.panels[i];
            if (panel.objectName === palettesName) palettes = panel;
            if (panel !== pluginDockPanel && panel.location === pluginDockPanel.location
                    && panel.groupName === pluginDockPanel.groupName && panel.isOpen() && !panel.floating)
                hasDestination = true;
        }
        if (!palettes) {
            console.warn("MuseScore MCP: missing Palettes dock");
            return false;
        }
        // Only bootstrap a hidden sidebar if there is no open tab to join.
        var openTemporarily = !hasDestination && !palettes.isOpen();
        var action = "toggle-palettes";
        try {
            if (!hasDestination) {
                if (openTemporarily) cmd(action);
                if (!palettes.isOpen() || palettes.floating || palettes.location !== pluginDockPanel.location)
                    return false;
            }
            if (pluginDockPanel.isOpen()) pluginDockPanel.close();
            palettes.objectName = "McpPalettesAnchor";
            pluginDockPanel.objectName = palettesName;
            cmd(action);
        } finally {
            pluginDockPanel.objectName = pluginPanelObjectName;
            palettes.objectName = palettesName;
            if (openTemporarily && palettes.isOpen()) palettes.close();
        }
        if (pluginDockPanel.floating && pluginDockPanel.isOpen()) pluginDockPanel.close();
        return pluginDockPanel.isOpen() && !pluginDockPanel.floating;
    }

    function shutdown() {
        console.log("MuseScore MCP shutdown");
        bridgeRunning = false;
        bridgeTimer.stop();
        abortHealthRequest();
        disconnectSocket();
        if (BridgeState.activeBridge === root) BridgeState.activeBridge = null;
    }

    function openBroker() {
        if (!bridgeRunning || socketConnecting || socketId >= 0) return;
        socketConnecting = true;
        connectingSince = Date.now();
        var generation = ++connectionGeneration;
        connectionAttempts += 1;
        console.log("MuseScore MCP socket attempt " + connectionAttempts + ", generation=" + generation);
        try {
            api.websocket.open("ws://127.0.0.1:8766/plugin", function(id) {
                console.log("MuseScore MCP socket connected, generation=" + generation);
                if (!bridgeRunning || generation !== connectionGeneration) {
                    try { api.websocket.close(id); } catch (e) {}
                    return;
                }
                socketConnecting = false;
                socketId = id;
                lastReplyAt = Date.now();
                api.websocket.onMessage(id, function(message) {
                    if (bridgeRunning && generation === connectionGeneration && id === socketId) {
                        processBrokerMessage(message);
                    }
                });
                console.log("MuseScore MCP registering instance");
                sendPacket({type: "register", instanceId: BridgeState.instanceId, score: safeScoreMetadata()});
            });
        } catch (e) {
            socketConnecting = false;
            console.log("MuseScore MCP connection failed: " + e.toString());
        }
    }

    function probeBroker() {
        if (!bridgeRunning || healthRequest || socketConnecting || socketId >= 0) return;
        // The native WebSocket API has no error callback and returns no ID on
        // failed connection. Probe first to avoid opening sockets while absent.
        var request = new XMLHttpRequest();
        healthRequest = request;
        request.onreadystatechange = function() {
            if (request.readyState !== XMLHttpRequest.DONE || healthRequest !== request) return;
            healthRequest = null;
            healthTimeout.stop();
            if (!bridgeRunning || request.status !== 200) return;
            try {
                var health = JSON.parse(request.responseText);
                if (health.service === "musescore-mcp-broker" && health.version === 1) openBroker();
            } catch (e) {
                // Another service on this port must not receive score metadata.
            }
        };
        try {
            request.open("GET", "http://127.0.0.1:8766/health");
            healthTimeout.start();
            request.send();
        } catch (e) {
            abortHealthRequest();
        }
    }

    function pollBridge() {
        if (!bridgeRunning) return;
        if (socketId >= 0) {
            if (Date.now() - lastReplyAt >= 15000) {
                console.log("MuseScore MCP heartbeat timeout; reconnecting");
                disconnectSocket();
            } else {
                sendPacket({type: "heartbeat", score: safeScoreMetadata()});
                return;
            }
        }
        if (socketConnecting) {
            if (Date.now() - connectingSince < 10000) return;
            // A stale connection, if it eventually succeeds, is closed by its
            // generation check. No commands are queued or replayed on reconnect.
            console.log("MuseScore MCP connect timeout; invalidating old callback");
            disconnectSocket();
        }
        // The native WebSocket connection works independently of QML HTTP
        // callbacks. Reuse it for recovery, with the existing generation guard
        // closing any stale connection before it can register or handle edits.
        openBroker();
    }

    function processBrokerMessage(message) {
        var packet;
        try {
            packet = JSON.parse(message);
        } catch (e) {
            return;
        }
        if (!packet || typeof packet !== "object") return;
        if (packet.type === "registered" || packet.type === "pong") {
            if (packet.type === "registered") registrationConfirmed = true;
            lastReplyAt = Date.now();
            return;
        }
        if (packet.type !== "command" || packet.id === undefined || !packet.command) return;
        var command = packet.command;
        var metadata = scoreMetadata();
        var currentScoreId = metadata ? metadata.scoreId : null;
        if (command.expectedScoreId !== undefined && command.expectedScoreId !== currentScoreId) {
            sendPacket({type: "response", id: packet.id, result: {
                status: "error", code: "score_changed",
                message: "The score in this MuseScore instance changed. Select the score again before issuing commands."
            }});
            return;
        }
        try {
            var result = processCommand(command);
            var envelope = result && result.error
                ? {status: "error", message: String(result.error), result: result}
                : {status: "success", result: result};
            sendPacket({type: "response", id: packet.id, result: envelope});
        } catch (e) {
            console.log("Error processing command: " + e.toString());
            sendPacket({type: "response", id: packet.id, result: {status: "error", message: e.toString()}});
        }
    }

    function processCommand(command) {
        console.log("Processing command: " + command.action);
        
        switch(command.action) {
            case "read_notation_events": return readNotationEvents(command.params);
            case "read_tablature_state": return readTablatureState(command.params);
            case "apply_tablature_plan": return applyTablaturePlan(command.params);
            case "apply_attack_relocation_plan": return applyAttackRelocationPlan(command.params);
            case "apply_notation_plan": return applyNotationPlan(command.params);
            case "arrange_notation_parts": return arrangeNotationParts(command.params);
            case "finish_notation_layout": return finishNotationLayout(command.params);
            case "apply_pedal_plan": return applyPedalPlan(command.params);
            case "apply_staff_text_plan": return applyStaffTextPlan(command.params);
            case "apply_let_ring_plan": return applyLetRingPlan(command.params);

            // File operations run outside score edit/undo transactions.
            case "getFileInfo":             return getFileInfo();
            case "saveCurrentScore":        return saveCurrentScore(command.params);
            case "writeScoreFile":          return writeScoreFile(command.params);
            // Explicit polyphonic voices (staff 0-based, voice 1-based).
            case "getVoiceContent":         return getVoiceContent(command.params);
            case "addVoiceNote":            return writeVoiceElement(command.params, false);
            case "addVoiceRest":            return writeVoiceElement(command.params, true);
            case "addVoiceTie":             return addVoiceTie(command.params);
            case "removeVoiceTie":          return removeVoiceTie(command.params);
            case "writeVoiceNotes":         return writeVoiceNotes(command.params);
            case "clearVoiceRange":         return clearVoiceRange(command.params);
            case "setScoreTitle":           return setScoreTitle(command.params);
            case "exchangeVoices":          return exchangeVoices(command.params);
            case "createVoice":             return changeVoiceContents(command.params, false);
            case "clearVoice":              return changeVoiceContents(command.params, true);
            // Core operations
            case "getScore":                return getScore(command.params);
            case "syncStateToSelection":    return syncStateToSelection();
            case "ping":                    return "pong";
            case "undo":                    return undo();
            case "goToBeginningOfScore":    return goToBeginningOfScore();
            case "processSequence":         return processSequence(command.params);

            // Navigation
            case "getCursorInfo":           return getCursorInfo(command.params);
            case "goToMeasure":             return goToMeasure(command.params);
            case "goToFinalMeasure":        return goToFinalMeasure(command.params);
            case "nextElement":             return nextElement(command.params);
            case "prevElement":             return prevElement(command.params);
            case "nextStaff":               return nextStaff(command.params);
            case "prevStaff":               return prevStaff(command.params);

            // Selection
            case "selectCurrentMeasure":    return selectCurrentMeasure(command.params);
            case "selectCustomRange":       return selectCustomRange(command.params);
            case "selectMeasures":          return selectMeasuresAction(command.params);

            // Notes & Music
            case "addNote":                 return addNote(command.params);
            case "addTie":                  return addTie(command.params);
            case "addTiedNote":             return addTiedNote(command.params);
            case "addRest":                 return addRest(command.params);
            case "addTuplet":               return addTuplet(command.params);
            case "addLyrics":               return addLyrics(command.params);

            // Measures
            case "appendMeasure":           return appendMeasure(command.params);
            case "insertMeasure":           return insertMeasure(command.params);
            case "deleteSelection":         return deleteSelection(command.params);
            case "deleteMeasures":          return deleteMeasures(command.params);

            // Staff & Instruments
            case "addInstrument":           return addInstrument(command.params);
            case "setStaffMute":            return setStaffMute(command.params);
            case "setInstrumentSound":      return setInstrumentSound(command.params);
            case "setTimeSignature":        return setTimeSignature(command.params);
            case "setTempo":                return setTempo(command.params);

            // Repeats & Formatting
            case "setRepeatBarlines":       return setRepeatBarlines(command.params);
            case "addVolta":                return addVolta(command.params);
            case "colorRange":              return colorRange(command.params);
            case "setStyle":                return setStyle(command.params);
            case "getStyle":                return getStyle(command.params);
            case "renderScore":             return renderScore(command.params);
            case "barNumbers":              return barNumbers();
            case "addRehearsalMark":        return addRehearsalMark(command.params);
            case "addMarker":               return addMarker(command.params);
            case "setChordSymbol":          return setChordSymbol(command.params);
            case "moveChordSymbol":         return moveChordSymbol(command.params);
            case "addBreak":                return addBreak(command.params);
            case "setMeasuresPerSystem":    return setMeasuresPerSystem(command.params);
            case "findElements":            return findElements(command.params);
            case "setProperties":           return setProperties(command.params);
            case "setMeasureStretch":       return setMeasureStretch(command.params);
            case "addSectionCounts":        return addSectionCounts(command.params);
            case "addHighlight":            return addHighlight(command.params);
            case "addLabel":                return addLabel(command.params);
            case "addText":                 return addText(command.params);
            case "addArticulation":         return addArticulation(command.params);
            case "removeArticulations":     return removeArticulations(command.params);
            case "addSlur":                 return addSlur(command.params);
            case "addHairpin":              return addHairpin(command.params);
            case "addFermata":              return addFermata(command.params);
            case "addDynamic":              return addDynamic(command.params);
            case "removeMarks":             return removeMarks(command.params);
            case "transposeRange":          return transposeRange(command.params);
            case "copyPassage":             return copyPassage(command.params);
            case "checkMeasures":           return checkMeasures(command.params);
            case "addChordMark":            return addChordMark(command.params);
            case "addLine":                 return addLine(command.params);
            case "ghostNotes":              return ghostNotes(command.params);
            case "beamOverRests":           return beamOverRests(command.params);
            case "removeAnnotations":       return removeAnnotations(command.params);
            case "highlightNotes":          return highlightNotes(command.params);
            case "highlightMarkings":       return highlightMarkings(command.params);
            case "highlightSymbols":        return highlightSymbols(command.params);

            // Measure numbers
            case "setMeasureNumbering":     return setMeasureNumbering(command.params);
            case "numberAsPlayed":          return numberAsPlayed(command.params);
            case "clearHighlights":         return clearHighlights(command.params);

            // Score files & parts
            case "scoreFileInfo":           return scoreFileInfo();
            case "ensureScoreId":           return ensureScoreId(command.params);
            case "saveScore":               return saveScore();
            case "exportScore":             return exportScore(command.params);
            case "openScore":               return openScore(command.params);
            case "reopenScore":             return reopenScore(command.params);
            case "removeParts":             return removeParts(command.params);

            default:
                throw new Error("Unknown command: " + command.action);
        }
    }

    // ========================================
    // UTILITY FUNCTIONS
    // ========================================

    function validateParams(params, required) {
        var missing = [];
        for (var i = 0; i < required.length; i++) {
            if (params[required[i]] === undefined) {
                missing.push(required[i]);
            }
        }
        return missing.length > 0 ? { error: "Missing required parameters: " + missing.join(", ") } : { valid: true };
    }

    // ========================================
    // MEASURE HELPERS
    // ========================================

    // Measure object for a 1-based measure number, or null when out of range.
    function getMeasure(number) {
        if (!curScore || number < 1) return null;
        var m = curScore.firstMeasure;
        for (var i = 1; m && i < number; i++) {
            m = m.nextMeasure;
        }
        return m;
    }

    function measureStartTick(m) {
        return m.firstSegment.tick;
    }

    function measureEndTick(m) {
        return m.nextMeasure ? measureStartTick(m.nextMeasure) : curScore.lastSegment.tick;
    }

    // Resolve a 1-based measure range (and optional staff range) to ticks.
    // endStaff is exclusive and defaults to the last staff.
    function measureRange(params) {
        var validation = validateParams(params, ["startMeasure"]);
        if (!validation.valid) return validation;

        var endMeasure = params.endMeasure || params.startMeasure;
        var first = getMeasure(params.startMeasure);
        var last = getMeasure(endMeasure);
        if (!first || !last || endMeasure < params.startMeasure) {
            return { error: "Invalid measure range " + params.startMeasure + "-" + endMeasure + " (score has " + curScore.nmeasures + " measures)" };
        }

        var startStaff = params.startStaff !== undefined ? params.startStaff : 0;
        var endStaff = params.endStaff !== undefined && params.endStaff !== null ? params.endStaff : curScore.nstaves;
        if (startStaff < 0 || endStaff > curScore.nstaves || startStaff >= endStaff) {
            return { error: "Invalid staff range " + startStaff + "-" + endStaff + " (score has " + curScore.nstaves + " staves, endStaff is exclusive)" };
        }

        return {
            valid: true,
            startMeasure: params.startMeasure,
            endMeasure: endMeasure,
            firstMeasure: first,
            lastMeasure: last,
            startTick: measureStartTick(first),
            endTick: measureEndTick(last),
            startStaff: startStaff,
            endStaff: endStaff
        };
    }

    // Length of one beat in ticks: the time signature's denominator (a quarter in 4/4, an eighth in 6/8).
    // The beat (1-based, to two decimals) a segment starts on in its measure, as findElements gives it.
    function beatOfSegment(seg) {
        var m = seg.parent;
        return Math.round((1 + (seg.tick - measureStartTick(m)) / beatTicks(m)) * 100) / 100;
    }

    function beatTicks(m) {
        var sig = m.timesigActual;
        return sig && sig.denominator ? 1920 / sig.denominator : 480;
    }

    // Narrow a measure range to beats: startBeat (1-based, fractions allowed) in the first measure,
    // endBeat (inclusive, the whole beat) in the last measure. Returns an error object or the range.
    function applyBeats(range, params) {
        if (params.startBeat !== undefined && params.startBeat !== null) {
            var startOffset = (params.startBeat - 1) * beatTicks(range.firstMeasure);
            if (params.startBeat < 1 || range.startTick + startOffset >= measureEndTick(range.firstMeasure)) {
                return { error: "Beat " + params.startBeat + " is outside measure " + range.startMeasure };
            }
            range.startTick += Math.round(startOffset);
        }
        if (params.endBeat !== undefined && params.endBeat !== null) {
            var lastStart = measureStartTick(range.lastMeasure);
            var endTick = lastStart + Math.round(params.endBeat * beatTicks(range.lastMeasure));
            if (params.endBeat < 1 || endTick > range.endTick) {
                return { error: "Beat " + params.endBeat + " is outside measure " + range.endMeasure };
            }
            range.endTick = endTick;
        }
        if (range.startTick >= range.endTick) return { error: "The beat range is empty" };
        return range;
    }

    // The end tick to pass to selectRange. A range that ends at the end of the score leaves the last
    // measure out (the selection is empty when that is the only one), and MuseScore then refuses actions
    // that need a selection (insert-measure, delete) or does nothing (time-delete); ending just past the
    // score's last segment takes it in.
    function selectionEndTick(endTick) {
        var scoreEnd = curScore.lastSegment.tick;
        return endTick >= scoreEnd ? scoreEnd + 1 : endTick;
    }

    function selectMeasureRange(range) {
        curScore.selection.clear();
        curScore.selection.selectRange(range.startTick, selectionEndTick(range.endTick), range.startStaff, range.endStaff);
        selectionState = {
            startStaff: range.startStaff,
            endStaff: range.endStaff,
            startTick: range.startTick,
            elements: {},
            totalDuration: range.endTick - range.startTick
        };
    }

    function executeWithUndo(operation) {
        if (!curScore) return { error: "No score open" };
        
        curScore.startCmd();
        try {
            var result = operation();
            curScore.endCmd();
            return result;
        } catch (e) {
            curScore.endCmd(true);
            return { error: e.toString() };
        }
    }

    function getNoteName(note) {
        const noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"];
        return noteNames[note % 12];
    }

    function getTpcName(tpc) {
        if (tpc === -1) return "Fbb";
        var tpcNames = [
            "Cbb", "Gbb", "Dbb", "Abb", "Ebb", "Bbb", "Fb",
            "Cb",  "Gb",  "Db",  "Ab",  "Eb",  "Bb",  "F",
            "C",   "G",   "D",   "A",   "E",   "B",   "F#",
            "C#",  "G#",  "D#",  "A#",  "E#",  "B#",  "F##",
            "C##", "G##", "D##", "A##", "E##", "B##", "F###"
        ];
        if (tpc >= 0 && tpc < tpcNames.length) {
            return tpcNames[tpc];
        }
        return "Unknown";
    }

    function getDurationName(duration) {
        const durationNames = ["LONG","BREVE","WHOLE","HALF","QUARTER","EIGHTH","16TH","32ND","64TH","128TH","256TH","512TH","1024TH","ZERO","MEASURE","INVALID"];
        return durationNames[duration] || "UNKNOWN";
    }

    // ========================================
    // CURSOR MANAGEMENT
    // ========================================

    function createCursor(params) {
        if (!curScore) throw new Error("No score open");
        
        if (!params || Object.keys(params).length === 0) {
            params = selectionState;
        }
        
        var cursor = curScore.newCursor();
        cursor.inputStateMode = Cursor.INPUT_STATE_SYNC_WITH_SCORE;
        
        // Set track
        if (params.startStaff !== undefined) cursor.staffIdx = params.startStaff;
        if (params.voice !== undefined) cursor.voice = params.voice;
        
        // Position cursor
        if (params.rewindMode !== undefined) {
            cursor.rewind(params.rewindMode);
        } else if (params.startTick !== undefined) {
            try {
                cursor.rewindToTick(params.startTick);
            } catch (e) {
                console.log("rewindToTick failed, using manual navigation");
                cursor.rewind(0);
                while (cursor.tick < params.startTick && cursor.next()) {}
            }
        } else if (params.measure !== undefined) {
            cursor.rewind(0);
            for (var i = 0; i < params.measure && cursor.nextMeasure(); i++) {}
        } else {
            cursor.rewind(0);
        }
        
        // Set duration
        if (params.duration) {
            cursor.setDuration(params.duration.numerator || 1, params.duration.denominator || 4);
        }
        
        return cursor;
    }

    function initCursorState() {
        if (!curScore) return "No score open";
        
        return executeWithUndo(function() {
            var cursor = curScore.newCursor();
            cursor.rewind(0);

            var startTick = cursor.tick;
            cursor.next();
            var endTick = cursor.tick;
            var element = cursor.element;

            selectionState = {
                startStaff: cursor.staffIdx,
                endStaff: cursor.staffIdx + 1,
                startTick: startTick,
                elements: element ? [processElement(element)] : []
            };
            
            curScore.selection.clear();
            curScore.selection.selectRange(startTick, endTick, 0, 0);
            
            return "Initialized at " + [startTick, endTick, 0, 0].join(',');
        });
    }

    // ========================================
    // ELEMENT PROCESSING
    // ========================================

    // The pitch a note is written at: the sounding pitch minus the staff's transposition (a B flat
    // instrument's written C sounds as B flat), unless the score is shown in concert pitch.
    // Without Staff.transpose (older MuseScore), the sounding pitch.
    function writtenPitch(note) {
        try {
            if (curScore.style.value("concertPitch")) return note.pitch;
            return note.pitch - note.staff.transpose(note.fraction).chromatic;
        } catch (e) {
            return note.pitch;
        }
    }

    // The ratio of the tuplet an element is in, and its written value: a 16th in a quintuplet is written as
    // a 16th (120 ticks) and lasts 4/5 of that, so the LilyPond output can write "16*4/5" for any ratio
    // instead of guessing it from the length in ticks. A tuplet inside another multiplies their ratios.
    function tupletOf(element) {
        var actual = 1;
        var normal = 1;
        for (var t = element.tuplet; t; t = t.tuplet) {
            actual *= t.actualNotes;
            normal *= t.normalNotes;
        }
        return { actual: actual, normal: normal, writtenTicks: element.duration ? element.duration.ticks : 0 };
    }

    function processElement(element) {
        if (!element) return null;
        if (element.name === "MeasureRepeat") {
            return {
                name: element.name,
                numMeasures: element.subtype || 1,
                durationTicks: element.actualDuration ? element.actualDuration.ticks : 0
            };
        }
        if (element.name !== "Chord" && element.name !== "Rest") return null;

        var base = {
            name: element.name,
            durationTicks: element.actualDuration ? element.actualDuration.ticks : 0,
            isTie: false,  // set below: true when a note of the chord is tied to the next note
            isTuplet: element.tuplet ? true : false
        };
        if (element.tuplet) base.tuplet = tupletOf(element);

        if (element.lyrics && element.lyrics.length > 0) {
            base.lyrics = [];
            for (var l = 0; l < element.lyrics.length; l++) {
                var lyr = element.lyrics[l];
                if (lyr) {
                    var held = lyr.lyricTicks;
                    base.lyrics.push({
                        text: lyr.text,
                        no: lyr.no,
                        syllabic: lyr.syllabic,
                        lyricTicks: held && held.ticks ? held.ticks : 0
                    });
                }
            }
        }

        if (element.name === "Chord") {
            base.notes = [];
            var notesObj = element.notes || {};
            var keys = Object.keys(notesObj);
            for (var k = 0; k < keys.length; k++) {
                var note = notesObj[keys[k]];
                var noteData = {
                    pitchMidi: note.pitch,
                    tpc: note.tpc,
                    pitchName: getTpcName(note.tpc)
                };
                // On a transposing staff the name (tpc) is the written note's but pitch is the sounding one:
                // report the written pitch too, so the octave can follow the name
                var written = writtenPitch(note);
                if (written !== note.pitch) noteData.pitchWritten = written;
                if (note.ghost) noteData.ghost = true;
                // Ties belong to single notes, not to the chord. Like ghost, only reported when present.
                if (note.tieForward) {
                    noteData.tieForward = true;
                    base.isTie = true;
                }
                if (note.tieBack) noteData.tieBack = true;
                base.notes.push(noteData);
            }
            var arts = element.articulations || [];
            if (arts.length) {
                base.articulations = [];
                for (var a = 0; a < arts.length; a++) base.articulations.push(articulationName(arts[a].symbol));
            }
            if (element.tremoloSingleChord) base.tremolo = true;
        }
                
        return base;
    }

    // ========================================
    // CORE OPERATIONS
    // ========================================

    // MuseScore 4.7 calls the undo action "action://notation/undo"; the old name "undo" is not a registered action
    // any more (cmd() only translates a few old names), so cmd("undo") did nothing. Undo is a command of its own,
    // so it also runs outside startCmd()/endCmd().
    function undo() {
        if (!curScore) return { error: "No score open" };
        cmd("action://notation/undo");
        return { success: true, message: "Undo successful" };
    }

    function goToBeginningOfScore() {
        var response = initCursorState();
        return { 
            success: true, 
            message: response, 
            currentSelection: selectionState,
            currentScore: getScoreSummary({ includeElements: false })
        };
    }

    function processSequence(params) {
        if (!curScore) return { error: "No score open" };
        if (!params.sequence) return { error: "No sequence specified" };

        var validCommands = [
            "getScore", "addNote", "addTie", "addTiedNote", "addRest", "addTuplet", "appendMeasure", "deleteSelection",
            "getCursorInfo", "goToMeasure", "nextElement", "prevElement", "nextStaff", "prevStaff",
            "selectCurrentMeasure", "processSequence", "insertMeasure", "goToFinalMeasure",
            "goToBeginningOfScore", "setTimeSignature", "addLyrics", "addInstrument",
            "setStaffMute", "setInstrumentSound", "setTempo",
            "selectMeasures", "setRepeatBarlines", "addVolta", "colorRange", "deleteMeasures",
            "setStyle", "addRehearsalMark", "addMarker", "setChordSymbol", "moveChordSymbol", "addBreak", "setMeasuresPerSystem", "findElements", "setProperties", "setMeasureStretch", "addSectionCounts", "removeParts", "addHighlight", "addLabel", "clearHighlights",
            "highlightNotes", "highlightMarkings", "highlightSymbols",
            "setMeasureNumbering", "numberAsPlayed", "addText", "removeAnnotations",
            "addArticulation", "removeArticulations", "ghostNotes", "beamOverRests"
        ];

        try {
            for (var i = 0; i < params.sequence.length; i++) {
                var command = params.sequence[i];
                if (!validCommands.includes(command.action)) {
                    throw new Error("Invalid command: " + command.action);
                }
                // A failing step stops the sequence, so later steps don't build on it and the
                // reply doesn't claim success. Each step is its own undo command, so earlier ones stay.
                var result = processCommand(command);
                if (result && typeof result === "object" && result.error !== undefined) {
                    return {
                        error: "Step " + (i + 1) + " of " + params.sequence.length + " (" + command.action +
                               ") failed: " + result.error + ". " +
                               (i ? "Steps 1-" + i + " were applied." : "No step was applied.")
                    };
                }
            }
            return { success: true, message: "Sequence processed", currentSelection: selectionState };
        } catch (e) {
            return { error: e.toString() };
        }
    }

    // ========================================
    // NAVIGATION FUNCTIONS
    // ========================================

    function syncStateToSelection() {
        if (!curScore) return { error: "No score open" };

        try {
            var selection = curScore.selection;
            var startSegment = selection.startSegment;
            var endSegment = selection.endSegment;
            // A selection that runs to the end of the score (see selectionEndTick) has no end segment
            var endTick = endSegment ? endSegment.tick : curScore.lastSegment.tick;

            if (startSegment) {
                var cursor = createCursor({
                    startTick: startSegment.tick,
                    startStaff: selection.startStaff    
                });

                var elementsMap = {};
                for (var st = selection.startStaff; st < selection.endStaff; st++) {
                    elementsMap[`staff${st}`] = [];
                }

                var currentSegment = startSegment;
                while (currentSegment && currentSegment.tick < endTick) {
                    for (var s = selection.startStaff; s < selection.endStaff; s++) {
                        for (var v = 0; v < 4; v++) {
                            var track = s * 4 + v;
                            var el = currentSegment.elementAt(track);
                            if (el) {
                                var processed = processElement(el);
                                if (processed) {
                                    processed.voice = v;
                                    processed.startTick = currentSegment.tick;
                                    elementsMap[`staff${s}`].push(processed);
                                }
                            }
                        }
                    }
                    currentSegment = currentSegment.next;
                }

                selectionState = {
                    startStaff: selection.startStaff,
                    endStaff: selection.endStaff,
                    startTick: startSegment.tick,
                    elements: elementsMap,
                    totalDuration: endTick - startSegment.tick
                };
            } else {
                var c = createCursor();
                if (c && c.element) {
                    var elElement = processElement(c.element);
                    elElement.startTick = c.tick;
                    // The cursor's staff, not selection.startStaff: with no selection that is 0, so the next note
                    // would go to the first staff.
                    var sStart = c.staffIdx;
                    var singleMap = {};
                    singleMap[`staff${sStart}`] = [elElement];
                    
                    selectionState = {
                        startStaff: sStart,
                        endStaff: sStart + 1,
                        startTick: c.tick,
                        elements: singleMap,
                        totalDuration: elElement.durationTicks
                    };
                } else {
                    return { error: "No valid selection or cursor elements found" };
                }
            }

            return { success: true, currentSelection: selectionState };
        } catch (e) {
            return { success: false, error: e.toString() };
        }
    }

    function getCursorInfo(params) {
        if (!curScore) return { error: "No score open" };
        
        syncStateToSelection();
        return { 
            success: true, 
            currentSelection: selectionState, 
            currentScore: params && params.verbose !== "false" ? getScoreSummary({ includeElements: false }) : null
        };
    }

    // Select one whole measure on every staff and move the cursor state to its first beat
    // (staff 0), where the next cursor action (addNote, setTimeSignature, addLyrics...) acts.
    // Selecting is not a score edit, so this runs outside startCmd()/endCmd(): inside a
    // command the new selection has no segments yet, syncStateToSelection() fell back to
    // the previous cursor position (often bar 1), and the following actions landed there.
    // The state is also set from the measure's own ticks in case the sync still disagrees.
    function selectWholeMeasure(range) {
        selectMeasureRange(range);
        var res = syncStateToSelection();
        if (res.error || selectionState.startTick !== range.startTick) {
            selectMeasureRange(range);
        }
        return { success: true, currentSelection: selectionState };
    }

    function goToMeasure(params) {
        var validation = validateParams(params, ["measure"]);
        if (!validation.valid) return validation;
        if (!curScore) return { error: "No score open" };
        if (params.measure < 1 || params.measure > curScore.nmeasures) {
            return { error: "Invalid measure number" };
        }

        var range = measureRange({ startMeasure: params.measure });
        if (!range.valid) return range;
        return selectWholeMeasure(range);
    }

    function nextElement(params) {
        return executeWithUndo(function() {
            syncStateToSelection();
            
            var cursor = createCursor({ 
                startTick: selectionState.startTick, 
                startStaff: selectionState.startStaff 
            });

            var numElements = params && params.numElements || 1;
            var success = true;
            for (var i = 0; i < numElements && success; i++) {
                success = cursor.next();
            }
            
            if (success) {
                var element = processElement(cursor.element);
                var startTick = cursor.tick;
                var staffIdx = cursor.staffIdx;
                
                // Check if we need to append a measure
                if (startTick + element.durationTicks >= curScore.lastSegment.tick) {
                    cmd("append-measure");
                }

                curScore.selection.clear();
                curScore.selection.selectRange(startTick, selectionEndTick(startTick + element.durationTicks), staffIdx, staffIdx + 1);

                selectionState = {
                    startStaff: staffIdx,
                    endStaff: staffIdx + 1,
                    startTick: startTick,
                    elements: [element],
                    totalDuration: element.durationTicks
                };
                
                return { success: true, currentSelection: selectionState };
            } else {
                // An error, not success: false, so processSequence stops and the tool fails
                return { error: "End of score reached" };
            }
        });
    }

    function prevElement(params) {
        return executeWithUndo(function() {
            syncStateToSelection();
            
            var cursor = createCursor({ 
                startTick: selectionState.startTick, 
                startStaff: selectionState.startStaff 
            });

            var endTick = cursor.tick;
            var numElements = params && params.numElements || 1;
            var success = true;
            
            for (var i = 0; i < numElements && success; i++) {
                success = cursor.prev();
            }

            if (success) {
                var element = processElement(cursor.element);
                var startTick = cursor.tick;
                var staffIdx = cursor.staffIdx;
                
                curScore.selection.clear();
                curScore.selection.selectRange(startTick, selectionEndTick(endTick), staffIdx, staffIdx + 1);

                selectionState = {
                    startStaff: staffIdx,
                    endStaff: staffIdx + 1,
                    startTick: startTick,
                    elements: [element],
                    totalDuration: endTick - startTick
                };
                
                return { success: true, currentSelection: selectionState };
            } else {
                return { error: "Beginning of score reached" };
            }
        });
    }

    function nextStaff(params) {
        return executeWithUndo(function() {
            syncStateToSelection();

            // From the first selected staff: goToMeasure selects every staff, and the cursor is on the first
            var newStaff = selectionState.startStaff + 1;
            if (newStaff >= curScore.nstaves) {
                return { error: "Already at the last staff" };
            }

            var cursor = createCursor({ 
                startTick: selectionState.startTick, 
                startStaff: newStaff 
            });

            var element = processElement(cursor.element);
            
            curScore.selection.clear();
            curScore.selection.selectRange(
                selectionState.startTick, 
                selectionEndTick(selectionState.startTick + element.durationTicks),
                newStaff, 
                newStaff + 1
            );

            selectionState = {
                startStaff: newStaff,
                endStaff: newStaff + 1,
                startTick: selectionState.startTick,
                elements: [element],
                totalDuration: element.durationTicks
            };

            return { success: true, currentSelection: selectionState };
        });
    }

    function prevStaff(params) {
        return executeWithUndo(function() {
            syncStateToSelection();

            if (selectionState.startStaff <= 0) {
                return { error: "Already at the first staff" };
            }

            var newStaff = selectionState.startStaff - 1;
            var cursor = createCursor({ 
                startTick: selectionState.startTick, 
                startStaff: newStaff 
            });

            var element = processElement(cursor.element);
            
            curScore.selection.clear();
            curScore.selection.selectRange(
                selectionState.startTick, 
                selectionEndTick(selectionState.startTick + element.durationTicks),
                newStaff, 
                newStaff + 1
            );

            selectionState = {
                startStaff: newStaff,
                endStaff: newStaff + 1,
                startTick: selectionState.startTick,
                elements: [element],
                totalDuration: element.durationTicks
            };

            return { success: true, currentSelection: selectionState };
        });
    }

    // The whole last measure on every staff, as goToMeasure selects a measure (also in a one-measure score).
    function goToFinalMeasure(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange({ startMeasure: curScore.nmeasures });
        if (!range.valid) return range;
        return selectWholeMeasure(range);
    }

    // ========================================
    // SELECTION FUNCTIONS
    // ========================================

    // Same stale-selection issue as goToMeasure, so it shares selectWholeMeasure().
    function selectCurrentMeasure() {
        if (!curScore) return { error: "No score open" };

        var tick = selectionState.startTick || 0;
        var number = 1;
        var m = curScore.firstMeasure;
        while (m && tick >= measureEndTick(m)) {
            m = m.nextMeasure;
            number++;
        }
        if (!m) return { error: "Invalid cursor position" };

        var result = selectWholeMeasure(measureRange({ startMeasure: number }));
        result.message = "Selected measure " + number;
        return result;
    }

    // endStaff is exclusive, as MuseScore's selection.selectRange() treats it and as the rest of this
    // plugin does (measureRange, syncStateToSelection, the range actions of processSequence): one staff
    // is startStaff = 2, endStaff = 3. The element map used to be built with an inclusive loop, so it
    // reported a staff MuseScore had not selected, and startStaff === endStaff selected nothing at all
    // while still reporting success, which sent the edits that followed to staff 0.
    function selectCustomRange(params) {
        var validation = validateParams(params, ["startTick", "endTick", "startStaff", "endStaff"]);
        if (!validation.valid) return validation;
        if (!curScore) return { error: "No score open" };
        if (params.startStaff < 0 || params.endStaff > curScore.nstaves || params.startStaff >= params.endStaff) {
            return { error: "Invalid staff range " + params.startStaff + "-" + params.endStaff + " (score has " +
                     curScore.nstaves + " staves, endStaff is exclusive)" };
        }

        return executeWithUndo(function() {
            var startTick = params.startTick;
            var endTick = params.endTick;
            var startStaff = params.startStaff;
            var endStaff = params.endStaff;

            // Visual GUI snap
            curScore.selection.clear();
            curScore.selection.selectRange(startTick, selectionEndTick(endTick), startStaff, endStaff);

            var elementsMap = {};
            for (var st = startStaff; st < endStaff; st++) {
                elementsMap[`staff${st}`] = [];
            }

            var c = createCursor({ startTick: 0, startStaff: startStaff });
            c.rewind(0);
            var currentSegment = c.segment;

            while (currentSegment && currentSegment.tick < startTick) {
                currentSegment = currentSegment.next;
            }

            while (currentSegment && currentSegment.tick < endTick) {
                for (var s = startStaff; s < endStaff; s++) {
                    for (var v = 0; v < 4; v++) {
                        var track = s * 4 + v;
                        var el = currentSegment.elementAt(track);
                        if (el) {
                            var processed = processElement(el);
                            if (processed) {
                                processed.voice = v;
                                processed.startTick = currentSegment.tick;
                                elementsMap[`staff${s}`].push(processed);
                            }
                        }
                    }
                }
                currentSegment = currentSegment.next;
            }

            selectionState = {
                startStaff: startStaff,
                endStaff: endStaff,
                startTick: startTick,
                elements: elementsMap,
                totalDuration: endTick - startTick
            };

            return { success: true, message: "Custom range mapped", currentSelection: selectionState };
        });
    }

    // ========================================
    // NOTE & MUSIC OPERATIONS
    // ========================================

    function addNote(params) {
        var validation = validateParams(params, ["pitch", "duration", "advanceCursorAfterAction"]);
        if (!validation.valid) return validation;

        if (!params.duration.numerator || !params.duration.denominator) {
            return { error: "Duration must be specified as { numerator: int, denominator: int }" };
        }

        return executeWithUndo(function() {
            syncStateToSelection();
            
            var cursor = createCursor();
            cursor.setDuration(params.duration.numerator, params.duration.denominator);
            
            // Melody is the default. Pass addToChord: true to stack a pitch on the current chord.
            var addToChord = params.addToChord === true;
            cursor.addNote(params.pitch, addToChord);
            var startTick = selectionState.startTick;
            var staffIdx = cursor.staffIdx;

            // Build the state from the position itself: reading the selection back with
            // syncStateToSelection() would give the old one, since MuseScore applies a new
            // selection only when the command ends. Advancing goes past the whole note, also
            // past the tied part of a note split at the barline (not onto it), but not past a
            // tie the chord added to already had.
            var currentSelection = params.advanceCursorAfterAction
                ? advanceCursorTo(tickAfter(startTick, staffIdx, !addToChord), staffIdx)
                : moveCursorTo(startTick, staffIdx);
            return {
                success: true,
                message: "Note added with pitch " + params.pitch,
                currentSelection: currentSelection
            };
        });
    }

    function chordPitches(chord) {
        var pitches = [];
        var notes = chord.notes || [];
        for (var i = 0; i < notes.length; i++) pitches.push(notes[i].pitch);
        return pitches;
    }

    function noteWithPitch(chord, pitch) {
        var notes = chord.notes || [];
        for (var i = 0; i < notes.length; i++) {
            if (notes[i].pitch === pitch) return notes[i];
        }
        return null;
    }

    // Tie notes of `first` to the same pitches in `second` (the next chord in the same staff and voice).
    // MuseScore's tie command does not refuse a note without a matching pitch in the next chord: it inserts
    // a new tied note and overwrites the music after it. So only notes whose pitch is in both chords are
    // selected. Returns { error } when nothing can be tied, else the tied, already tied and skipped pitches.
    // Throws when MuseScore did not make a tie, which rolls the whole action back.
    // `voice` (1-based) is for the explicit voice tools; without it the legacy cursor (voice 1) is used.
    function tieMatchingNotes(first, second, firstTick, staffIdx, requested, voice) {
        var firstPitches = chordPitches(first);
        var secondPitches = chordPitches(second);
        var candidates = requested || firstPitches;
        var toTie = [];
        var alreadyTied = [];
        var skipped = [];
        var seen = [];
        for (var i = 0; i < candidates.length; i++) {
            var pitch = candidates[i];
            if (seen.indexOf(pitch) >= 0) continue;
            seen.push(pitch);
            var note = noteWithPitch(first, pitch);
            if (!note || secondPitches.indexOf(pitch) < 0) {
                skipped.push(pitch);
            } else if (note.tieForward) {
                alreadyTied.push(pitch);
            } else {
                toTie.push(note);
            }
        }
        if (toTie.length === 0 && alreadyTied.length === 0) {
            return {
                error: "No pitch to tie: the chord at the cursor has [" + firstPitches.join(", ") +
                    "], the next chord has [" + secondPitches.join(", ") + "]" +
                    (requested ? ", requested [" + requested.join(", ") + "]" : "")
            };
        }

        if (toTie.length > 0) {
            curScore.selection.clear();
            for (var t = 0; t < toTie.length; t++) curScore.selection.select(toTie[t], t > 0);
            cmd("tie");
        }

        // Check the result on a fresh cursor
        var check = voice === undefined ? createCursor({ startTick: firstTick, startStaff: staffIdx })
                                        : explicitVoiceCursor(staffIdx, voice, firstTick);
        var tied = [];
        for (var n = 0; n < toTie.length; n++) {
            var tiedNote = noteWithPitch(check.element, toTie[n].pitch);
            if (!tiedNote || !tiedNote.tieForward) {
                throw new Error("MuseScore did not tie pitch " + toTie[n].pitch);
            }
            tied.push(toTie[n].pitch);
        }
        return { tied: tied, alreadyTied: alreadyTied, skipped: skipped };
    }

    // Put the cursor on the element at `tick` and return the new cursor state. MuseScore applies a new
    // selection only when the command ends, so reading it back here (syncStateToSelection) would still give
    // the old one. The state is built directly instead, as nextElement does.
    // The tick right after the chord or rest at `tick`: past its actual duration (which counts tuplets) and,
    // with followTies, past the tied parts MuseScore splits a note into when it crosses a barline.
    function tickAfter(tick, staffIdx, followTies) {
        var t = tick;
        while (true) {
            var el = createCursor({ startTick: t, startStaff: staffIdx }).element;
            if (!el || !el.actualDuration || el.actualDuration.ticks <= 0) return t;
            t += el.actualDuration.ticks;
            var tied = followTies && el.notes && el.notes.length > 0 && el.notes[0].tieForward;
            if (!tied) return t;
        }
    }

    // moveCursorTo for a cursor that advances: at the end of the score a measure is appended first, so the
    // next note has a place (as nextElement does at the last note) instead of overwriting the one before.
    function advanceCursorTo(tick, staffIdx) {
        if (tick >= curScore.lastSegment.tick) cmd("append-measure");
        return moveCursorTo(tick, staffIdx);
    }

    function moveCursorTo(tick, staffIdx) {
        var element = processElement(createCursor({ startTick: tick, startStaff: staffIdx }).element);
        var ticks = element ? element.durationTicks : 0;
        curScore.selection.clear();
        if (ticks > 0) curScore.selection.selectRange(tick, selectionEndTick(tick + ticks), staffIdx, staffIdx + 1);
        if (element) element.startTick = tick;
        var staffMap = {};
        staffMap["staff" + staffIdx] = element ? [element] : [];
        selectionState = {
            startStaff: staffIdx,
            endStaff: staffIdx + 1,
            startTick: tick,
            elements: staffMap,
            totalDuration: ticks
        };
        return selectionState;
    }

    function tieMessage(result) {
        return "Tied " + (result.tied.length ? "pitch " + result.tied.join(", ") : "nothing new") +
            (result.alreadyTied.length ? " (already tied: " + result.alreadyTied.join(", ") + ")" : "");
    }

    // Tie notes of the chord at the cursor to the same pitches in the next chord (same staff and voice).
    // Afterwards the cursor is on the second chord, so another addTie continues a tie chain.
    function addTie(params) {
        params = params || {};

        return executeWithUndo(function() {
            syncStateToSelection();

            var cursor = createCursor({ startTick: selectionState.startTick, startStaff: selectionState.startStaff });
            var first = cursor.element;
            var firstTick = cursor.tick;
            if (!first || first.name !== "Chord") {
                return { error: "No note or chord at the cursor to tie from" };
            }
            if (!cursor.next() || !cursor.element) {
                return { error: "No note or chord after the cursor to tie to" };
            }
            var second = cursor.element;
            var secondTick = cursor.tick;
            var staffIdx = cursor.staffIdx;
            if (second.name !== "Chord") {
                return { error: "The element after the cursor is a rest: a tie needs a note of the same pitch" };
            }

            var requested = params.pitches && params.pitches.length ? params.pitches : null;
            var result = tieMatchingNotes(first, second, firstTick, staffIdx, requested);
            if (result.error) return result;

            return {
                success: true,
                message: tieMessage(result),
                tiedPitches: result.tied,
                alreadyTied: result.alreadyTied,
                skippedPitches: result.skipped,
                currentSelection: moveCursorTo(secondTick, staffIdx)
            };
        });
    }

    // Write the next note or chord at the cursor, tied to the chord before the cursor: like "+" in
    // MuseScore's note input. The new chord gets the given duration and the pitches of the chord before,
    // or only the given ones, plus extraPitches without a tie. The whole chord is written before tying:
    // MuseScore treats tied chords as one, so a pitch added to the second chord after the tie would also be
    // added (and tied) to the first. Writing and tying are one undo step; a failed tie removes the note again.
    function addTiedNote(params) {
        var validation = validateParams(params, ["duration", "advanceCursorAfterAction"]);
        if (!validation.valid) return validation;
        if (!params.duration.numerator || !params.duration.denominator) {
            return { error: "Duration must be specified as { numerator: int, denominator: int }" };
        }

        return executeWithUndo(function() {
            syncStateToSelection();

            var cursor = createCursor({ startTick: selectionState.startTick, startStaff: selectionState.startStaff });
            var tick = cursor.tick;
            var staffIdx = cursor.staffIdx;
            if (!cursor.prev() || !cursor.element || cursor.element.name !== "Chord") {
                return { error: "No note or chord before the cursor to tie from" };
            }
            var previousTick = cursor.tick;
            var previousPitches = chordPitches(cursor.element);

            var pitches = [];
            var missing = [];
            var requested = params.pitches && params.pitches.length ? params.pitches : previousPitches;
            for (var i = 0; i < requested.length; i++) {
                if (pitches.indexOf(requested[i]) >= 0) continue;
                if (previousPitches.indexOf(requested[i]) < 0) missing.push(requested[i]);
                else pitches.push(requested[i]);
            }
            if (missing.length > 0) {
                return {
                    error: "Pitch " + missing.join(", ") + " is not in the chord before the cursor [" +
                        previousPitches.join(", ") + "]: a tie needs the same pitch"
                };
            }

            var chordPitchList = pitches.slice();
            var extra = params.extraPitches || [];
            for (var x = 0; x < extra.length; x++) {
                if (chordPitchList.indexOf(extra[x]) < 0) chordPitchList.push(extra[x]);
            }

            // Write the whole new chord first, as addNote does
            var writer = createCursor({ startTick: tick, startStaff: staffIdx });
            writer.setDuration(params.duration.numerator, params.duration.denominator);
            writer.addNote(chordPitchList[0], false);
            for (var p = 1; p < chordPitchList.length; p++) {
                writer.rewindToTick(tick);
                writer.addNote(chordPitchList[p], true);
            }

            var previous = createCursor({ startTick: previousTick, startStaff: staffIdx }).element;
            var written = createCursor({ startTick: tick, startStaff: staffIdx }).element;
            var result = tieMatchingNotes(previous, written, previousTick, staffIdx, pitches);
            if (result.error) throw new Error(result.error);  // rolls the written chord back as well

            // Advancing skips the whole written duration: a note longer than the rest of the bar is split by
            // MuseScore into tied notes, and the cursor must not land on the second part
            var target = tick;
            if (params.advanceCursorAfterAction) {
                target = tick + 1920 * params.duration.numerator / params.duration.denominator;
            }

            return {
                success: true,
                message: "Added tied " + (chordPitchList.length > 1 ? "chord " : "note ") + chordPitchList.join(", ") +
                    (chordPitchList.length > pitches.length ? " (tied: " + pitches.join(", ") + ")" : ""),
                tiedPitches: result.tied,
                currentSelection: moveCursorTo(target, staffIdx)
            };
        });
    }

    function addRest(params) {
        var validation = validateParams(params, ["duration", "advanceCursorAfterAction"]);
        if (!validation.valid) return validation;

        if (!params.duration.numerator || !params.duration.denominator) {
            return { error: "Duration must be specified as { numerator: int, denominator: int }" };
        }

        return executeWithUndo(function() {
            syncStateToSelection();
            
            var cursor = createCursor();
            cursor.setDuration(params.duration.numerator, params.duration.denominator);
            cursor.addRest();
            cursor.rewindToTick(selectionState.startTick);

            if (params.advanceCursorAfterAction) {
                cursor.next();
            }

            var element = processElement(cursor.element);
            var startTick = cursor.tick;
            var staffIdx = cursor.staffIdx;

            curScore.selection.clear();
            curScore.selection.selectRange(startTick, selectionEndTick(startTick + element.durationTicks), staffIdx, staffIdx + 1);

            selectionState = {
                startStaff: staffIdx,
                endStaff: staffIdx + 1,
                startTick: startTick,
                elements: [element],
                totalDuration: element.durationTicks
            };

            return { success: true, message: "Rest added", currentSelection: selectionState };
        });
    }

    function addTuplet(params) {
        var validation = validateParams(params, ["ratio", "duration", "advanceCursorAfterAction"]);
        if (!validation.valid) return validation;

        if (!params.ratio.numerator || !params.ratio.denominator || 
            !params.duration.numerator || !params.duration.denominator) {
            return { error: "Ratio and duration must be specified as { numerator: int, denominator: int }" };
        }
        
        return executeWithUndo(function() {
            syncStateToSelection();

            var cursor = createCursor();
            var startTick = cursor.tick;
            var staffIdx = cursor.staffIdx;
            cursor.setDuration(params.duration.numerator, params.duration.denominator);

            var ratio = fraction(params.ratio.numerator, params.ratio.denominator);
            var duration = fraction(params.duration.numerator, params.duration.denominator);

            cursor.addTuplet(ratio, duration);

            // Without advancing, the cursor stays on the tuplet's first slot, so the following addNotes fill it
            // slot by slot. Advancing moves past the whole tuplet (duration is its total length). The state is
            // built from the position, as in addNote, and MuseScore's selection follows it.
            var currentSelection = params.advanceCursorAfterAction
                ? advanceCursorTo(startTick + 1920 * params.duration.numerator / params.duration.denominator, staffIdx)
                : moveCursorTo(startTick, staffIdx);
            return {
                success: true,
                message: "Tuplet " + params.ratio.numerator + ":" + params.ratio.denominator + " added",
                currentSelection: currentSelection
            };
        });
    }

    // One entry per chord from the cursor; rests are skipped and take no entry.
    //   "Hel-"     a syllable ending in "-" is joined to the next syllable with a hyphen
    //   "" or "_"  the chord gets no syllable: the previous one is held over it (a melisma),
    //              drawn as an extender line unless that syllable is hyphenated
    // No Lyrics element is ever created with empty text: MuseScore never keeps one itself, and
    // typing "_" (the extender key) into a score holding such placeholders crashed MuseScore.
    function addLyrics(params) {
        if (!params.lyrics || !Array.isArray(params.lyrics) || params.lyrics.length === 0) {
            return { error: "Lyrics must be specified as an array of strings" };
        }

        return executeWithUndo(function() {
            syncStateToSelection();

            var cursor = createCursor({
                startTick: selectionState.startTick,
                startStaff: selectionState.startStaff
            });

            var lyricsArray = params.lyrics.slice();
            var verse = params.verse || 0;
            var addedCount = 0;
            var heldCount = 0;
            var skippedCount = 0;
            var previous = null;  // last syllable placed: { lyric, tick, hyphen }

            while (cursor.element && lyricsArray.length > 0) {
                var element = cursor.element;

                if (element.type === Element.CHORD || element.name === "Chord") {
                    var text = String(lyricsArray.shift());
                    if (text === "" || text === "_") {
                        // lyricTicks runs from the syllable to the start of the last chord it is held over
                        if (previous && !previous.hyphen) {
                            previous.lyric.lyricTicks = fraction(cursor.tick - previous.tick, 1920);
                        }
                        heldCount++;
                    } else {
                        var hyphen = text.length > 1 && text.charAt(text.length - 1) === "-";
                        if (hyphen) text = text.slice(0, -1);
                        var inWord = previous !== null && previous.hyphen;

                        var lyr = newElement(Element.LYRICS);
                        lyr.text = text;
                        lyr.verse = verse;
                        lyr.syllabic = hyphen ? (inWord ? Lyrics.MIDDLE : Lyrics.BEGIN)
                                              : (inWord ? Lyrics.END : Lyrics.SINGLE);
                        cursor.add(lyr);
                        previous = { lyric: lyr, tick: cursor.tick, hyphen: hyphen };
                        addedCount++;
                    }
                } else if (element.type === Element.REST || element.name === "Rest") {
                    skippedCount++;
                }

                if (!cursor.next()) break;
            }
            
            var finalElement = processElement(cursor.element) || selectionState.elements[0];
            var finalTick = cursor.tick;
            var staffIdx = cursor.staffIdx;
            
            selectionState = {
                startStaff: staffIdx,
                endStaff: staffIdx + 1,
                startTick: finalTick,
                elements: [finalElement],
                totalDuration: finalElement.durationTicks || selectionState.totalDuration
            };
            
            curScore.selection.clear();
            curScore.selection.selectRange(finalTick, selectionEndTick(finalTick + (finalElement.durationTicks || 0)), staffIdx, staffIdx + 1);
            
            var message = `Added ${addedCount} lyrics`;
            if (heldCount > 0) message += `, held ${heldCount} notes`;
            if (skippedCount > 0) message += `, skipped ${skippedCount} rests`;
            if (lyricsArray.length > 0) message += `, ${lyricsArray.length} lyrics remaining`;

            return {
                success: true,
                message: message,
                addedCount: addedCount,
                heldCount: heldCount,
                skippedCount: skippedCount,
                remainingLyrics: lyricsArray,
                currentSelection: selectionState
            };
        });
    }

    // ========================================
    // MEASURE OPERATIONS
    // ========================================

    function appendMeasure(params) {
        return executeWithUndo(function() {
            var count = params && params.count || 1;
            
            for (var i = 0; i < count; i++) {
                cmd("append-measure");
            }
            
            return { 
                success: true, 
                message: count + " measure(s) appended",
                currentSelection: selectionState
            };
        });
    }

    function insertMeasure(params) {
        return executeWithUndo(function() {
            cmd("insert-measure");
            syncStateToSelection();
            
            return { 
                success: true, 
                message: "Measure inserted",
                currentSelection: selectionState
            };
        });
    }

    function deleteSelection(params) {
        return executeWithUndo(function() {
            if (params && params.measure) {
                createCursor({ measure: params.measure });
            }
            
            cmd("delete");
            
            return { 
                success: true, 
                message: "Selection deleted",
                currentSelection: selectionState
            };
        });
    }

    // Remove whole measures (all staves). Runs MuseScore's own "Remove selected range"
    // action, which manages its own undo step, so it is not wrapped in executeWithUndo.
    // Delete whole measures. Measures inside a multi-measure rest can't be selected (time-delete then does
    // nothing and reports no error), so multi-measure rests are switched off meanwhile; the measure count is
    // checked afterwards.
    function deleteMeasures(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange({ startMeasure: params.startMeasure, endMeasure: params.endMeasure });
        if (!range.valid) return range;
        var before = curScore.nmeasures;
        var expected = range.endMeasure - range.startMeasure + 1;
        if (expected >= before) return { error: "A score must keep at least one measure" };

        var mmRests = curScore.style ? curScore.style.value("createMultiMeasureRests") : false;
        if (mmRests) {
            setStyle({ key: "createMultiMeasureRests", value: false });
            range = measureRange({ startMeasure: params.startMeasure, endMeasure: params.endMeasure });
        }
        selectMeasureRange(range);
        cmd("time-delete");
        curScore.selection.clear();
        selectionState = { startStaff: 0, endStaff: 1, startTick: 0, elements: {} };
        if (mmRests) setStyle({ key: "createMultiMeasureRests", value: true });

        var deleted = before - curScore.nmeasures;
        if (deleted !== expected) {
            return { error: "MuseScore deleted " + deleted + " of the " + expected + " measures " + range.startMeasure +
                     "-" + range.endMeasure + " (the score now has " + curScore.nmeasures + "). Select them in " +
                     "MuseScore and press Ctrl+Del." };
        }
        return {
            success: true,
            message: "Deleted measures " + range.startMeasure + "-" + range.endMeasure +
                     "; later measures are renumbered. Cursor reset to the start of the score.",
            numMeasures: curScore.nmeasures
        };
    }

    // ========================================
    // STAFF & INSTRUMENT OPERATIONS
    // ========================================

    function addInstrument(params) {
        var validation = validateParams(params, ["instrumentId"]);
        if (!validation.valid) return validation;
        
        return executeWithUndo(function() {
            curScore.appendPart(params.instrumentId);
            return { success: true, message: "Instrument " + params.instrumentId + " added" };
        });
    }

    function setStaffMute(params) {
        var validation = validateParams(params, ["staff"]);
        if (!validation.valid) return validation;
        
        return executeWithUndo(function() {
            var staff = curScore.staves && curScore.staves[params.staff] || 
                       (typeof curScore.staff === "function" ? curScore.staff(params.staff) : null);
            
            if (staff) {
                staff.invisible = Boolean(params.mute);
                return { success: true, message: "Staff " + (params.mute ? "muted" : "unmuted") };
            } else {
                return { error: "Staff not found" };
            }
        });
    }

    function setInstrumentSound(params) {
        var validation = validateParams(params, ["staff", "instrumentId"]);
        if (!validation.valid) return validation;
        
        return executeWithUndo(function() {
            cmd("instruments");
            return { success: true, message: "Instrument dialog opened, manual selection required" };
        });
    }

    function setTimeSignature(params) {
        var validation = validateParams(params, ["numerator", "denominator"]);
        if (!validation.valid) return validation;
        
        return executeWithUndo(function() {
            var cursor = createCursor();
            var currTick = cursor.tick;
            var currStaff = cursor.staffIdx;

            var ts = newElement(Element.TIMESIG);
            ts.timesig = fraction(params.numerator, params.denominator);
            cursor.add(ts);

            return { 
                success: true, 
                message: "Time signature set to " + params.numerator + "/" + params.denominator
            };
        });
    }

    function setTempo(params) {
        var validation = validateParams(params, ["bpm"]);
        if (!validation.valid) return validation;
        
        var cursorParams = undefined;
        if (params.measure !== undefined && params.measure !== null) {
            var range = measureRange({ startMeasure: params.measure, startStaff: 0, endStaff: 1 });
            if (!range.valid) return range;
            cursorParams = { startTick: range.startTick, startStaff: 0 };
        }

        return executeWithUndo(function() {
            var cursor = createCursor(cursorParams);

            var tempo = newElement(Element.TEMPO_TEXT);
            tempo.tempo = params.bpm / 60.0;
            tempo.text = "♩ = " + params.bpm;
            
            cursor.add(tempo);
            
            return { success: true, message: "Tempo set to " + params.bpm + " BPM" };
        });
    }

    // ========================================
    // REPEATS & FORMATTING
    // ========================================

    function selectMeasuresAction(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;

        selectMeasureRange(range);
        return {
            success: true,
            message: "Selected measures " + range.startMeasure + "-" + range.endMeasure +
                     ", staves " + range.startStaff + "-" + (range.endStaff - 1),
            startTick: range.startTick,
            endTick: range.endTick,
            startStaff: range.startStaff,
            endStaff: range.endStaff
        };
    }

    // measure.repeatStart / repeatEnd are writable from plugins only in MuseScore 4.6+.
    // On older versions the bars are selected so the user can apply the palette items.
    function setRepeatBarlines(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange({ startMeasure: params.startMeasure, endMeasure: params.endMeasure });
        if (!range.valid) return range;

        var playCount = params.playCount || 2;
        var clear = params.clear === true;
        var label = "measures " + range.startMeasure + "-" + range.endMeasure;

        if (typeof range.firstMeasure.repeatStart === "undefined") {
            selectMeasureRange(range);
            return {
                success: false,
                fallback: "manual",
                message: "This MuseScore version does not let plugins set repeat barlines (needs MuseScore 4.6+). " +
                         label + " are now selected: in the Repeats & jumps palette click the start repeat sign, " +
                         "then the end repeat sign." +
                         (playCount !== 2 ? " Then set the play count to " + playCount + " in the measure properties." : "")
            };
        }

        return executeWithUndo(function() {
            range.firstMeasure.repeatStart = !clear;
            range.lastMeasure.repeatEnd = !clear;
            range.lastMeasure.repeatCount = clear ? 2 : playCount;
            return {
                success: true,
                message: clear
                    ? "Repeat barlines removed from " + label
                    : "Repeat barlines set around " + label + " (played " + playCount + " times)"
            };
        });
    }

    // Experimental: plugins have no dedicated volta API, so this builds the spanner by hand
    // and adds it through Cursor.add. Falls back to selecting the bars for the palette.
    function addVolta(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange({ startMeasure: params.startMeasure, endMeasure: params.endMeasure, startStaff: 0, endStaff: 1 });
        if (!range.valid) return range;

        var endings = params.endings && params.endings.length ? params.endings : [1];
        var text = params.text || (endings.join(", ") + ".");
        var label = "measures " + range.startMeasure + "-" + range.endMeasure;

        var result = executeWithUndo(function() {
            var volta = newElement(Element.VOLTA);
            volta.spannerTick = fraction(range.startTick, 1920);
            volta.spannerTicks = fraction(range.endTick - range.startTick, 1920);
            volta.beginText = text;
            try {
                volta.volta_ending = endings;
            } catch (e) {
                console.log("Could not set volta endings: " + e.toString());
            }

            var cursor = curScore.newCursor();
            cursor.staffIdx = 0;
            cursor.voice = 0;
            cursor.rewindToTick(range.startTick);
            cursor.add(volta);
            return { success: true };
        });

        selectMeasureRange(range);
        if (result && result.error) {
            return {
                success: false,
                fallback: "manual",
                message: "Could not add the volta from the plugin (" + result.error + "). " + label +
                         " are now selected: click the matching volta in the Repeats & jumps palette, then edit its text to '" + text + "'."
            };
        }
        return {
            success: true,
            experimental: true,
            message: "Volta '" + text + "' requested over " + label + ". This uses an experimental plugin route: " +
                     "check the score. If no volta appears, press Ctrl+Z and, with the bars still selected, " +
                     "click the volta in the Repeats & jumps palette."
        };
    }

    function setColor(element, color) {
        if (!element) return 0;
        try {
            element.color = color;
            return 1;
        } catch (e) {
            return 0;
        }
    }

    // Color a chord (notes, accidentals, dots, ties, stem, hook, beam) or a rest. Returns the number of notes/rests colored.
    function paintElement(element, color) {
        if (element.name === "Rest" || element.name === "MeasureRepeat") return setColor(element, color);
        if (element.name !== "Chord") return 0;

        var count = 0;
        var notesObj = element.notes || {};
        var keys = Object.keys(notesObj);
        for (var k = 0; k < keys.length; k++) {
            var note = notesObj[keys[k]];
            count += setColor(note, color);
            setColor(note.accidental, color);
            setColor(note.tieForward, color);
            var dots = note.dots || [];
            for (var d = 0; d < dots.length; d++) {
                setColor(dots[d], color);
            }
        }
        setColor(element.stem, color);
        setColor(element.stemSlash, color);
        setColor(element.hook, color);
        setColor(element.beam, color);
        // Grace notes, e.g. the small slashed note of a flam, belong to the main chord
        var graces = element.graceNotes || [];
        for (var g = 0; g < graces.length; g++) {
            count += paintElement(graces[g], color);
        }
        return count;
    }

    function colorRange(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        range = applyBeats(range, params);
        if (range.error) return range;

        var color = params.color || "#000000";
        var voices = params.voices && params.voices.length ? params.voices : [0, 1, 2, 3];

        return executeWithUndo(function() {
            var count = 0;
            var seg = range.firstMeasure.firstSegment;
            while (seg && seg.tick < range.startTick) {
                seg = seg.next;
            }
            while (seg && seg.tick < range.endTick) {
                for (var s = range.startStaff; s < range.endStaff; s++) {
                    for (var i = 0; i < voices.length; i++) {
                        var el = seg.elementAt(s * 4 + voices[i]);
                        if (el) count += paintElement(el, color);
                    }
                }
                seg = seg.next;
            }
            return {
                success: true,
                colored: count,
                message: "Colored " + count + " note(s)/rest(s) " + color + " in measures " +
                         range.startMeasure + "-" + range.endMeasure +
                         (params.startBeat || params.endBeat ? " (beats " + (params.startBeat || 1) + " to " + (params.endBeat || "end") + ")" : "") +
                         ", staves " + range.startStaff + "-" + (range.endStaff - 1)
            };
        });
    }

    function setStyle(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["key", "value"]);
        if (!validation.valid) return validation;

        // setValue ignores a key MuseScore doesn't have (e.g. a removed one), so check it first and
        // report the value read back rather than the one asked for.
        if (curScore.style.value(params.key) === undefined) return { error: "Unknown style key: " + params.key };

        return executeWithUndo(function() {
            curScore.style.setValue(params.key, params.value);
            var value = curScore.style.value(params.key);
            return { success: true, key: params.key, value: value, message: "Style " + params.key + " is " + value };
        });
    }

    // Engraved pages for the render tool: the score as <path>.pdf, and each measure's box on its page
    // in staff spaces (the unit of pagePos and bbox), which the server uses to crop bars. A PDF, not
    // PNG: the PNG export writes every page at the preferences' resolution (1200 DPI by default).
    // A measure inside a multi-measure rest is not laid out and gets null.
    function renderScore(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["path"]);
        if (!validation.valid) return validation;

        if (!writeScore(curScore, params.path + ".pdf", "pdf")) return { error: "MuseScore could not write the score as PDF" };
        var measures = [];
        var pageSize = null;
        for (var m = curScore.firstMeasure; m; m = m.nextMeasure) {
            var system = m.parent;
            var page = system && system.name === "System" ? system.parent : null;
            if (!page || page.name !== "Page" || !m.bbox || m.bbox.width <= 0) {
                measures.push(null);
                continue;
            }
            if (!pageSize) pageSize = page.bbox;
            var box = {
                page: page.pagenumber,
                x: m.pagePos.x + m.bbox.x,
                y: m.pagePos.y + m.bbox.y,
                width: m.bbox.width,
                height: m.bbox.height
            };
            box.content = contentBoxOf(m, box, true);
            box.notes = contentBoxOf(m, box, false);
            measures.push(box);
        }
        return {
            success: true,
            pages: curScore.npages,
            pageWidth: pageSize ? pageSize.width : null,
            pageHeight: pageSize ? pageSize.height : null,
            measures: measures,
            numbers: displayedNumbers()
        };
    }

    // The box, in staff spaces on the page, around the measure and everything attached to it that
    // may stick out of it: markers and jumps (a To Coda sign past the barline), chord symbols, texts
    // and other annotations, notes on ledger lines, lyrics. The render tool crops to it. Without
    // attachments, only the staves, notes, rests and stems: where the neighbouring systems stop a crop.
    function contentBoxOf(measure, box, attachments) {
        var r = { x0: box.x, y0: box.y, x1: box.x + box.width, y1: box.y + box.height };
        function add(e) {
            if (!e || !e.bbox || !e.pagePos || (e.bbox.width <= 0 && e.bbox.height <= 0)) return;
            var x = e.pagePos.x + e.bbox.x, y = e.pagePos.y + e.bbox.y;
            r.x0 = Math.min(r.x0, x); r.y0 = Math.min(r.y0, y);
            r.x1 = Math.max(r.x1, x + e.bbox.width); r.y1 = Math.max(r.y1, y + e.bbox.height);
        }
        var els = attachments ? (measure.elements || []) : [];
        for (var i = 0; i < els.length; i++) {
            if (els[i].type !== Element.LAYOUT_BREAK) add(els[i]);
        }
        var end = measureEndTick(measure);
        for (var seg = measure.firstSegment; seg && seg.tick < end; seg = seg.next) {
            var annotations = attachments ? (seg.annotations || []) : [];
            for (var a = 0; a < annotations.length; a++) add(annotations[a]);
            for (var t = 0; t < curScore.ntracks; t++) {
                var el = seg.elementAt(t);
                if (!el) continue;
                add(el);
                var notes = el.notes || [];
                for (var n = 0; n < notes.length; n++) add(notes[n]);
                var lyrics = attachments ? (el.lyrics || []) : [];
                for (var l = 0; l < lyrics.length; l++) add(lyrics[l]);
            }
        }
        return { x: r.x0, y: r.y0, width: r.x1 - r.x0, height: r.y1 - r.y0 };
    }

    function getStyle(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["keys"]);
        if (!validation.valid) return validation;

        var styles = {};
        var unknown = [];
        for (var i = 0; i < params.keys.length; i++) {
            var value = curScore.style.value(params.keys[i]);
            if (value === undefined) unknown.push(params.keys[i]);
            else styles[params.keys[i]] = value;
        }
        return { success: true, styles: styles, unknown: unknown };
    }

    // Highlighter band: a thick, semi-transparent text line behind one staff's notes over a range of
    // measures (or beats); it follows the bars across system breaks. A line's drawn segments only exist
    // after layout, so the score is laid out mid-command and the segments are then moved onto the staff
    // with automatic placement off (otherwise MuseScore pushes the band above the notes).
    function addHighlight(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        range = applyBeats(range, params);
        if (range.error) return range;

        var color = params.color || "#59FFE600";
        var width = params.width !== undefined ? params.width : 5.0;          // spatium: the 4-space staff plus 0.5 above and below
        var offsetY = params.offsetY !== undefined ? params.offsetY : bandOffsetY(2);   // centers the band on the staff

        return executeWithUndo(function() {
            var lines = [];
            for (var s = range.startStaff; s < range.endStaff; s++) {
                var line = newElement(Element.TEXTLINE);
                line.spannerTick = fraction(range.startTick, 1920);
                line.spannerTicks = fraction(range.endTick - range.startTick, 1920);
                line.spannerTrack2 = s * 4;
                line.lineWidth = width;
                line.lineColor = color;
                line.autoplace = false;
                line.z = 1;

                var cursor = curScore.newCursor();
                cursor.staffIdx = s;
                cursor.voice = 0;
                cursor.rewindToTick(range.startTick);
                cursor.add(line);
                lines.push(line);
            }

            curScore.doLayout(fraction(range.startTick, 1920), fraction(range.endTick, 1920));
            var placed = 0;
            for (var i = 0; i < lines.length; i++) {
                var segments = lines[i].spannerSegments || [];
                for (var j = 0; j < segments.length; j++) {
                    segments[j].autoplace = false;
                    segments[j].offset = Qt.point(0, offsetY);
                    placed++;
                }
            }
            return {
                success: true,
                experimental: true,
                added: lines.length,
                placedSegments: placed,
                message: "Highlighted measures " + range.startMeasure + "-" + range.endMeasure +
                         " on staves " + range.startStaff + "-" + (range.endStaff - 1)
            };
        });
    }

    // Offset that puts the center of a highlight line (autoplace off) at centerY spaces below the staff's top
    // line. Measured by rendering with the default text line style (textLinePosAbove = (0, -1)), where the
    // offset equals the center; adjusted if the score changes that style.
    function bandOffsetY(centerY) {
        var pos = curScore.style ? curScore.style.value("textLinePosAbove") : null;
        var y = pos && typeof pos.y === "number" && Math.abs(pos.y) < 20 ? pos.y : -1;
        return centerY + (-1 - y);
    }

    // Page y of a staff's top line in a measure: the y of that staff's barline, else the measure's own y.
    function staffTopY(m, staff) {
        for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
            var el = seg.elementAt(staff * 4);
            if (el && el.name === "BarLine") return el.pagePos.y;
        }
        return m.pagePos.y;
    }

    // Extent of a laid-out element: x on the page, y relative to its staff's top line, in spaces.
    function elementExtent(el, staffTop) {
        var p = el.pagePos;
        var b = el.bbox;
        return { x0: p.x + b.x, x1: p.x + b.x + b.width, y0: p.y + b.y - staffTop, y1: p.y + b.y + b.height - staffTop };
    }

    function extentFor(el, m, staff, pad) {
        var top = staffTopY(m, staff);
        var e = elementExtent(el, top);
        return { measure: m, staff: staff, systemY: top, x0: e.x0 - pad, x1: e.x1 + pad, y0: e.y0 - pad, y1: e.y1 + pad };
    }

    // Merge extents that overlap (or nearly touch) horizontally on the same staff and system.
    function mergeExtents(extents, gap) {
        extents.sort(function(a, b) { return a.staff - b.staff || a.systemY - b.systemY || a.x0 - b.x0; });
        var merged = [];
        for (var i = 0; i < extents.length; i++) {
            var e = extents[i];
            var last = merged.length ? merged[merged.length - 1] : null;
            if (last && last.staff === e.staff && Math.abs(last.systemY - e.systemY) < 0.01 && e.x0 <= last.x1 + gap) {
                last.x1 = Math.max(last.x1, e.x1);
                last.y0 = Math.min(last.y0, e.y0);
                last.y1 = Math.max(last.y1, e.y1);
            } else {
                merged.push({ measure: e.measure, staff: e.staff, systemY: e.systemY, x0: e.x0, x1: e.x1, y0: e.y0, y1: e.y1 });
            }
        }
        return merged;
    }

    // Translucent boxes covering page x-ranges over the full staff height (plus margin), stretched further
    // to cover the box's elements when they stick out of the staff (y0/y1, relative to the top line).
    // A text line per box, anchored to the box's measure, then (after a mid-command layout) moved and
    // resized to the exact range. Call inside a command.
    function addColumnBoxes(boxes, color, margin) {
        for (var k = 0; k < boxes.length; k++) {
            var b = boxes[k];
            b.top = Math.min(-margin, b.y0 !== undefined ? b.y0 : 0);
            b.bottom = Math.max(4 + margin, b.y1 !== undefined ? b.y1 : 4);
        }
        var lines = [];
        var minTick = -1, maxTick = 0;
        for (var i = 0; i < boxes.length; i++) {
            var m = boxes[i].measure;
            var start = measureStartTick(m);
            var end = measureEndTick(m);
            var line = newElement(Element.TEXTLINE);
            line.spannerTick = fraction(start, 1920);
            line.spannerTicks = fraction(end - start, 1920);
            line.spannerTrack2 = boxes[i].staff * 4;
            line.lineWidth = boxes[i].bottom - boxes[i].top;
            line.lineColor = color;
            line.autoplace = false;
            line.z = 1;
            var cursor = curScore.newCursor();
            cursor.staffIdx = boxes[i].staff;
            cursor.voice = 0;
            cursor.rewindToTick(start);
            cursor.add(line);
            lines.push(line);
            if (minTick < 0 || start < minTick) minTick = start;
            if (end > maxTick) maxTick = end;
        }
        if (!lines.length) return 0;

        curScore.doLayout(fraction(minTick, 1920), fraction(maxTick, 1920));
        var placed = 0;
        for (var j = 0; j < lines.length; j++) {
            var segments = lines[j].spannerSegments || [];
            if (!segments.length) continue;
            var seg = segments[0];
            var startX = seg.pagePos.x;
            var length = seg.pos2.x;
            seg.autoplace = false;
            seg.offset = Qt.point(boxes[j].x0 - startX, bandOffsetY((boxes[j].top + boxes[j].bottom) / 2));
            seg.userOff2 = Qt.point((boxes[j].x1 - boxes[j].x0) - length, 0);
            placed++;
        }
        return placed;
    }

    // Full-height boxes around individual notes (e.g. only the crash of a kick+crash chord). Hits whose
    // boxes would touch are merged into one box.
    function highlightNotes(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        range = applyBeats(range, params);
        if (range.error) return range;

        var color = params.color || "#73FFD600";
        var pitches = params.pitches && params.pitches.length ? params.pitches : null;
        var voices = params.voices && params.voices.length ? params.voices : [0, 1, 2, 3];
        var pad = params.padding !== undefined ? params.padding : 0.2;
        var margin = params.margin !== undefined ? params.margin : 0.5;

        var extents = [];
        var hits = 0;
        for (var m = range.firstMeasure; m; m = m.nextMeasure) {
            for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                if (seg.tick < range.startTick || seg.tick >= range.endTick) continue;
                for (var s = range.startStaff; s < range.endStaff; s++) {
                    for (var v = 0; v < voices.length; v++) {
                        var el = seg.elementAt(s * 4 + voices[v]);
                        if (!el || el.name !== "Chord") continue;
                        var notes = el.notes || [];
                        for (var n = 0; n < notes.length; n++) {
                            if (pitches && pitches.indexOf(notes[n].pitch) === -1) continue;
                            extents.push(extentFor(notes[n], m, s, pad));
                            hits++;
                        }
                    }
                }
            }
            if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
        }
        if (!hits) return { success: true, highlighted: 0, boxes: 0, message: "No matching notes in the range" };

        var boxes = mergeExtents(extents, 2 * pad);
        return executeWithUndo(function() {
            var placed = addColumnBoxes(boxes, color, margin);
            return { success: true, highlighted: hits, boxes: placed,
                     message: "Highlighted " + hits + " note(s) with " + placed + " box(es)" };
        });
    }

    function isRepeatBarline(barline) {
        var type = barline.barlineType;
        return (type & (4 | 8 | 64)) !== 0;  // start repeat, end repeat, end-start repeat
    }

    // Time signatures, repeat barlines and measure-repeat signs in a range: highlighted with full-height
    // boxes (mode "highlight") or recolored (mode "color"; clear resets them to black).
    function highlightSymbols(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        var kinds = params.kinds && params.kinds.length ? params.kinds : ["time_signatures", "repeat_barlines", "measure_repeats"];
        var mode = params.mode || "highlight";
        var color = params.color || (mode === "color" ? "#5DADE2" : "#99A7D8F0");
        if (params.clear) color = "#000000";
        var pad = params.padding !== undefined ? params.padding : 0.25;
        var margin = params.margin !== undefined ? params.margin : 0.5;

        var found = [];
        var counts = { time_signatures: 0, repeat_barlines: 0, measure_repeats: 0 };
        for (var m = range.firstMeasure; m; m = m.nextMeasure) {
            for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                for (var s = range.startStaff; s < range.endStaff; s++) {
                    var el = seg.elementAt(s * 4);
                    if (!el) continue;
                    var kind = null;
                    if (el.name === "TimeSig") kind = "time_signatures";
                    else if (el.name === "BarLine" && isRepeatBarline(el)) kind = "repeat_barlines";
                    else if (el.name === "MeasureRepeat") kind = "measure_repeats";
                    if (!kind || kinds.indexOf(kind) === -1) continue;
                    found.push({ element: el, measure: m, staff: s });
                    counts[kind]++;
                }
            }
            if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
        }
        if (!found.length) return { success: true, found: counts, message: "No matching symbols in the range" };

        return executeWithUndo(function() {
            if (mode === "color") {
                for (var i = 0; i < found.length; i++) found[i].element.color = color;
                return { success: true, found: counts, message: (params.clear ? "Reset " : "Colored ") + found.length + " symbol(s)" };
            }
            var extents = [];
            for (var j = 0; j < found.length; j++) {
                extents.push(extentFor(found[j].element, found[j].measure, found[j].staff, pad));
            }
            var placed = addColumnBoxes(mergeExtents(extents, 0), color, margin);
            return { success: true, found: counts, boxes: placed, message: "Highlighted " + found.length + " symbol(s) with " + placed + " box(es)" };
        });
    }

    // A translucent box behind markings such as dynamics, set on each marking's own text frame.
    function highlightMarkings(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        var types = params.types && params.types.length ? params.types : ["Dynamic"];
        var color = params.color || "#8CFFD600";
        var clear = params.clear === true;

        return executeWithUndo(function() {
            var count = 0;
            var found = forEachMarking(range, types, function(marking) {
                if (clear) {
                    if (isMarkingHighlight(marking)) {
                        marking.frameType = 0;
                        count++;
                    }
                } else {
                    marking.frameType = 1;
                    marking.frameBgColor = color;
                    marking.frameFgColor = "#00000000";
                    count++;
                }
            });
            return {
                success: true,
                found: found,
                changed: count,
                message: (clear ? "Removed the highlight from " : "Highlighted ") + count + " of " + found +
                         " marking(s) (" + types.join(", ") + ")"
            };
        });
    }

    // Call fn for each annotation of the given types (Dynamic, StaffText, Tempo, ...) in the range; returns how many.
    function forEachMarking(range, types, fn) {
        var found = 0;
        var seg = range.firstMeasure.firstSegment;
        while (seg && seg.tick < range.endTick) {
            var annotations = seg.annotations || [];
            for (var a = 0; a < annotations.length; a++) {
                var ann = annotations[a];
                var staff = Math.floor(ann.track / 4);
                if (types.indexOf(ann.name) !== -1 && staff >= range.startStaff && staff < range.endStaff) {
                    found++;
                    fn(ann, seg);
                }
            }
            seg = seg.next;
        }
        return found;
    }

    function isTranslucent(color) {
        return color && color.a !== undefined && color.a < 1;
    }

    function isMarkingHighlight(marking) {
        return marking.frameType && isTranslucent(marking.frameBgColor);
    }

    // A staff text in a colored box, e.g. a section tag.
    function addLabel(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure", "text"]);
        if (!validation.valid) return validation;
        var staff = params.staff || 0;
        var range = measureRange({ startMeasure: params.measure, startStaff: staff, endStaff: staff + 1 });
        if (!range.valid) return range;

        return executeWithUndo(function() {
            var cursor = createCursor({ startTick: range.startTick, startStaff: staff });
            var label = newElement(Element.STAFF_TEXT);
            label.text = params.text;
            label.frameType = 1;  // square frame
            label.frameBgColor = params.background || "#FFF2A8";
            label.frameFgColor = params.border || "#000000";
            if (params.color) label.color = params.color;
            cursor.add(label);
            return { success: true, message: "Label '" + params.text + "' added at measure " + params.measure + ", staff " + staff };
        });
    }

    // Free text at a measure (and beat) with its own look: size in points, bold/italic, color, above/below.
    // kind "expression" makes an expression text (italic and below the staff by default in MuseScore).
    function addText(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure", "text"]);
        if (!validation.valid) return validation;
        var staff = params.staff || 0;
        var range = measureRange({ startMeasure: params.measure, startStaff: staff, endStaff: staff + 1 });
        if (!range.valid) return range;
        range = applyBeats(range, { startBeat: params.beat });
        if (range.error) return range;

        return executeWithUndo(function() {
            var cursor = createCursor({ startTick: range.startTick, startStaff: staff });
            var text = newElement(params.kind === "expression" ? Element.EXPRESSION : Element.STAFF_TEXT);
            text.text = params.text;
            if (params.fontSize) text.fontSize = params.fontSize;
            if (params.bold !== undefined || params.italic !== undefined) {
                text.fontStyle = (params.bold ? 1 : 0) | (params.italic ? 2 : 0);
            }
            if (params.color) text.color = params.color;
            if (params.placement) text.placement = params.placement === "below" ? 1 : 0;
            cursor.add(text);
            return { success: true, message: "Text '" + params.text + "' added at measure " + params.measure + ", staff " + staff };
        });
    }

    // Remove texts and marks in a range. kinds: "texts" (staff/expression text without a box: add_text),
    // "labels" (boxed staff text: add_label), "rehearsal_marks", "tempo", "voltas", "markers" (Segno, Coda,
    // To Coda, Fine), "jumps" (D.C., D.S.…), "chord_symbols" and "breaks" (system, page and section breaks);
    // markers, jumps and breaks belong to the measure, not to a staff.
    // `contains` limits text-based kinds to elements whose text contains that string (e.g. "*"), or equals
    // it when `exact` is true.
    function removeAnnotations(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        var kinds = params.kinds && params.kinds.length ? params.kinds : ["texts"];
        var contains = params.contains || "";
        var exact = params.exact === true;
        // beat: only what is on this beat of each measure; markers, jumps, voltas and breaks have none
        var beat = params.beat !== undefined && params.beat !== null ? params.beat : null;
        var removed = { texts: 0, labels: 0, rehearsal_marks: 0, tempo: 0, voltas: 0, markers: 0, jumps: 0,
                        chord_symbols: 0, breaks: 0 };
        var targets = [];

        forEachMarking(range, ["StaffText", "Expression", "RehearsalMark", "Tempo", "TempoText", "Harmony"], function(ann, seg) {
            var kind;
            if (ann.name === "Harmony") kind = "chord_symbols";
            else if (ann.name === "RehearsalMark") kind = "rehearsal_marks";
            else if (ann.name === "Tempo" || ann.name === "TempoText") kind = "tempo";
            else kind = ann.frameType && !isTranslucent(ann.frameBgColor) ? "labels" : "texts";
            if (kinds.indexOf(kind) === -1) return;
            if (beat !== null && beatOfSegment(seg) !== beat) return;
            var plain = String(ann.text || "").replace(/<[^>]*>/g, "");
            if (contains && (exact ? plain !== contains : plain.indexOf(contains) === -1)) return;
            targets.push(ann);
            removed[kind]++;
        });
        if (kinds.indexOf("voltas") !== -1 && beat === null) {
            var spanners = curScore.spanners || [];
            for (var i = 0; i < spanners.length; i++) {
                var sp = spanners[i];
                var tick = sp.spannerTick ? sp.spannerTick.ticks : -1;
                if (sp.name === "Volta" && tick >= range.startTick && tick < range.endTick) {
                    targets.push(sp);
                    removed.voltas++;
                }
            }
        }
        // Markers and jumps hang on the measure, not on a staff
        if (beat === null && (kinds.indexOf("markers") !== -1 || kinds.indexOf("jumps") !== -1
                || kinds.indexOf("breaks") !== -1)) {
            for (var m = range.firstMeasure; m; m = m.nextMeasure) {
                var els = m.elements || [];
                for (var e = 0; e < els.length; e++) {
                    var mk = els[e].type === Element.MARKER ? "markers" : els[e].type === Element.JUMP ? "jumps"
                        : els[e].type === Element.LAYOUT_BREAK ? "breaks" : "";
                    if (mk && kinds.indexOf(mk) !== -1) {
                        targets.push(els[e]);
                        removed[mk]++;
                    }
                }
                if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
            }
        }
        if (!targets.length) return { success: true, removed: removed, message: "Nothing to remove" };

        var result = executeWithUndo(function() {
            for (var t = 0; t < targets.length; t++) removeElement(targets[t]);
            return { success: true };
        });
        if (result && result.error) return result;
        return { success: true, removed: removed, message: "Removed " + targets.length + " element(s)" };
    }

    // ========================================
    // EXPRESSION MARKINGS (slurs, fermatas, dynamics, hairpins)
    // ========================================

    // The chord or rest of a staff and voice at a measure (1-based, by position) and beat (1-based): the one
    // starting on that beat, or else the one still sounding then.
    function chordRestAt(measure, beat, staff, voice) {
        var m = getMeasure(measure);
        if (!m) return { error: "No measure " + measure + " (score has " + curScore.nmeasures + " measures)" };
        if (staff < 0 || staff >= curScore.nstaves) return { error: "No staff " + staff };
        if (voice < 0 || voice > 3) return { error: "Voice must be 0-3" };
        // beat "last": the last chord or rest of the measure
        var tick = beat === "last" ? measureEndTick(m) - 1 : measureStartTick(m) + Math.round(((beat || 1) - 1) * beatTicks(m));
        if (tick >= measureEndTick(m)) return { error: "Beat " + beat + " is outside measure " + measure };
        var found = null;
        for (var seg = m.firstSegment; seg && seg.tick <= tick; seg = seg.nextInMeasure) {
            var el = seg.elementAt(staff * 4 + voice);
            if (el && (el.name === "Chord" || el.name === "Rest")) found = { element: el, segment: seg, tick: seg.tick };
        }
        if (!found) return { error: "No note or rest in staff " + staff + ", voice " + (voice + 1) + " at measure " + measure + ", beat " + (beat || 1) };
        return found;
    }

    function spannersOf(kind, startTick, endTick, staves, voice) {
        var out = [];
        var spanners = curScore.spanners || [];
        for (var i = 0; i < spanners.length; i++) {
            var sp = spanners[i];
            if (sp.name !== kind) continue;
            var tick = sp.spannerTick ? sp.spannerTick.ticks : -1;
            if (tick < startTick || tick >= endTick) continue;
            var track = sp.track;
            if (staves && staves.indexOf(Math.floor(track / 4)) === -1) continue;
            if (voice !== undefined && voice !== null && track % 4 !== voice) continue;
            out.push(sp);
        }
        return out;
    }

    // A slur from the chord at (startMeasure, startBeat) to the chord at (endMeasure, endBeat), in one staff and voice.
    function addSlur(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["startMeasure", "endMeasure"]);
        if (!validation.valid) return validation;
        var staff = params.staff || 0;
        var voice = params.voice || 0;
        var a = chordRestAt(params.startMeasure, params.startBeat, staff, voice);
        if (a.error) return a;
        var b = chordRestAt(params.endMeasure, params.endBeat || "last", staff, voice);
        if (b.error) return b;
        if (a.element.name !== "Chord" || b.element.name !== "Chord") return { error: "A slur must start and end on notes, not rests" };
        if (b.tick <= a.tick) return { error: "The slur's end must come after its start" };
        var track = staff * 4 + voice;
        if (spannersOf("Slur", a.tick, a.tick + 1, [staff], voice).length) {
            var existing = spannersOf("Slur", a.tick, a.tick + 1, [staff], voice)[0];
            if (existing.spannerTick.ticks + existing.spannerTicks.ticks === b.tick) return { success: true, message: "This slur is already there" };
        }

        return executeWithUndo(function() {
            curScore.selection.clear();
            curScore.selection.select(a.element.notes[0], false);
            curScore.selection.select(b.element.notes[0], true);
            cmd("add-slur");
            var made = spannersOf("Slur", a.tick, a.tick + 1, [staff], voice);
            var ok = false;
            for (var i = 0; i < made.length; i++) {
                if (made[i].spannerTick.ticks + made[i].spannerTicks.ticks === b.tick) ok = true;
            }
            if (!ok) throw new Error("MuseScore did not add the slur");
            curScore.selection.clear();
            return { success: true, message: "Slur added in staff " + staff + ", voice " + (voice + 1) };
        });
    }

    // A crescendo or diminuendo hairpin from the chord at the start to the end of the chord at the end.
    function addHairpin(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["startMeasure", "endMeasure"]);
        if (!validation.valid) return validation;
        var staff = params.staff || 0;
        var a = chordRestAt(params.startMeasure, params.startBeat, staff, 0);
        if (a.error) return a;
        var b = chordRestAt(params.endMeasure, params.endBeat || "last", staff, 0);
        if (b.error) return b;
        var endTick = b.tick + b.element.actualDuration.ticks;
        if (endTick <= a.tick) return { error: "The hairpin's end must come after its start" };
        var before = spannersOf("HairPin", 0, 1e9, [staff]).length;

        return executeWithUndo(function() {
            var hp = newElement(Element.HAIRPIN);
            hp.spannerTick = fraction(a.tick, 1920);
            hp.spannerTicks = fraction(endTick - a.tick, 1920);
            hp.hairpinType = params.type === "diminuendo" ? 1 : 0;
            var cursor = curScore.newCursor();
            cursor.staffIdx = staff;
            cursor.voice = 0;
            cursor.rewindToTick(a.tick);
            cursor.add(hp);
            if (spannersOf("HairPin", 0, 1e9, [staff]).length <= before) throw new Error("MuseScore did not add the hairpin");
            curScore.selection.clear();
            return { success: true, message: (params.type === "diminuendo" ? "Diminuendo" : "Crescendo") + " added in staff " + staff };
        });
    }

    function fermataSymbols() {
        return { normal: SymId.fermataAbove, short: SymId.fermataShortAbove, long: SymId.fermataLongAbove,
                 very_long: SymId.fermataVeryLongAbove };
    }

    function dynamicSymbols() {
        return { ppp: ["Piano", "Piano", "Piano"], pp: ["Piano", "Piano"], p: ["Piano"], mp: ["Mezzo", "Piano"],
                 mf: ["Mezzo", "Forte"], f: ["Forte"], ff: ["Forte", "Forte"], fff: ["Forte", "Forte", "Forte"],
                 sf: ["Sforzando", "Forte"], sfz: ["Sforzando", "Forte", "Z"], fp: ["Forte", "Piano"] };
    }

    function staffList(params) {
        var first = params.startStaff || 0;
        var end = params.endStaff !== undefined && params.endStaff !== null ? params.endStaff : curScore.nstaves;
        var list = [];
        for (var s = first; s < end && s < curScore.nstaves; s++) list.push(s);
        return list;
    }

    function annotationsAt(seg, kind, staff) {
        var out = [];
        var anns = seg.annotations || [];
        for (var i = 0; i < anns.length; i++) {
            if (anns[i].name === kind && Math.floor(anns[i].track / 4) === staff) out.push(anns[i]);
        }
        return out;
    }

    // A fermata (kind "normal", "short", "long", "very_long") on the chord or rest at a measure and beat, in each staff.
    // A dynamic (p, mf, ...) works the same way through addDynamic.
    function addFermata(params) { return addSegmentMark(params, "Fermata"); }
    function addDynamic(params) { return addSegmentMark(params, "Dynamic"); }

    function addSegmentMark(params, kind) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, kind === "Dynamic" ? ["measure", "dynamic"] : ["measure"]);
        if (!validation.valid) return validation;
        var voice = params.voice || 0;
        var value = kind === "Dynamic" ? params.dynamic : (params.kind || "normal");
        var table = kind === "Dynamic" ? dynamicSymbols() : fermataSymbols();
        if (table[value] === undefined) return { error: "Unknown " + kind.toLowerCase() + " " + value };
        var staves = staffList(params);
        var places = [];
        for (var i = 0; i < staves.length; i++) {
            var at = chordRestAt(params.measure, params.beat, staves[i], voice);
            if (at.error) { if (staves.length === 1) return at; continue; }
            places.push({ staff: staves[i], at: at });
        }
        if (!places.length) return { error: "No note or rest there" };

        return executeWithUndo(function() {
            var added = 0, replaced = 0;
            for (var p = 0; p < places.length; p++) {
                var old = annotationsAt(places[p].at.segment, kind, places[p].staff);
                for (var o = 0; o < old.length; o++) { removeElement(old[o]); replaced++; }
                var el = newElement(kind === "Dynamic" ? Element.DYNAMIC : Element.FERMATA);
                if (kind === "Dynamic") {
                    var syms = table[value], text = "";
                    for (var s = 0; s < syms.length; s++) text += "<sym>dynamic" + syms[s] + "</sym>";
                    var types = { ppp: 4, pp: 5, p: 6, mp: 7, mf: 8, f: 9, ff: 10, fff: 11, fp: 15, sf: 17, sfz: 18 };
                    try { el.dynamicType = types[value]; } catch (e) { console.log("dynamicType: " + e); }
                    el.text = text;
                } else {
                    el.symbol = table[value];
                }
                var cursor = curScore.newCursor();
                cursor.staffIdx = places[p].staff;
                cursor.voice = voice;
                cursor.rewindToTick(places[p].at.tick);
                cursor.add(el);
                added++;
            }
            return { success: true, added: added, replaced: replaced,
                     message: "Added " + (kind === "Dynamic" ? value : value + " fermata") + " to " + added + " staff/staves" };
        });
    }

    // Remove slurs, hairpins, fermatas and/or dynamics that start in a range of measures (beats allowed) and staves.
    function removeMarks(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        range = applyBeats(range, params);
        if (range.error) return range;
        var kinds = params.kinds && params.kinds.length ? params.kinds : ["slurs", "hairpins", "fermatas", "dynamics"];
        var staves = [];
        for (var s = range.startStaff; s < range.endStaff; s++) staves.push(s);
        var voice = params.voice !== undefined ? params.voice : null;
        var targets = [];
        var removed = { slurs: 0, hairpins: 0, fermatas: 0, dynamics: 0, lines: 0 };
        var spKinds = { slurs: "Slur", hairpins: "HairPin", lines: ["Trill", "Ottava", "Pedal", "GradualTempoChange"] };
        for (var k in spKinds) {
            if (kinds.indexOf(k) === -1) continue;
            var names = [].concat(spKinds[k]);
            var sps = [];
            for (var nn = 0; nn < names.length; nn++)
                sps = sps.concat(spannersOf(names[nn], range.startTick, range.endTick, staves, k === "slurs" ? voice : null));
            for (var i = 0; i < sps.length; i++) { targets.push(sps[i]); removed[k]++; }
        }
        var segKinds = { fermatas: "Fermata", dynamics: "Dynamic" };
        for (var m = range.firstMeasure; m; m = m.nextMeasure) {
            for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                if (seg.tick < range.startTick || seg.tick >= range.endTick) continue;
                for (var sk in segKinds) {
                    if (kinds.indexOf(sk) === -1) continue;
                    for (var st = 0; st < staves.length; st++) {
                        var anns = annotationsAt(seg, segKinds[sk], staves[st]);
                        for (var a = 0; a < anns.length; a++) { targets.push(anns[a]); removed[sk]++; }
                    }
                }
            }
            if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
        }
        if (!targets.length) return { success: true, removed: removed, message: "Nothing to remove" };
        var result = executeWithUndo(function() {
            for (var t = 0; t < targets.length; t++) removeElement(targets[t]);
            return { success: true };
        });
        if (result && result.error) return result;
        return { success: true, removed: removed };
    }

    // ========================================
    // COPY, TRANSPOSE, CHECK BARS
    // ========================================

    // Pitches of every note in a range and staves (to check a transposition).
    function rangePitches(range) {
        var out = [];
        forEachChord(range, [0, 1, 2, 3], function(chord) {
            var notes = chord.notes || [];
            for (var n = 0; n < notes.length; n++) out.push(notes[n].pitch);
        });
        return out;
    }

    // Transpose the notes of a range of measures (beats allowed) and staves by a number of semitones,
    // as the up/down arrow keys do (MuseScore picks the spelling).
    function transposeRange(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        range = applyBeats(range, params);
        if (range.error) return range;
        var semitones = params.semitones || 0;
        if (!semitones) return { error: "semitones must not be 0" };
        if (Math.abs(semitones) > 48) return { error: "At most 4 octaves" };
        var before = rangePitches(range);
        if (!before.length) return { error: "No notes in that range" };

        // MuseScore's pitch commands are their own undo steps: run outside startCmd (inside, they crash it)
        return (function() {
            curScore.selection.clear();
            curScore.selection.selectRange(range.startTick, selectionEndTick(range.endTick), range.startStaff, range.endStaff);
            var steps = Math.abs(semitones);
            var octaves = Math.floor(steps / 12);
            for (var o = 0; o < octaves; o++) cmd(semitones > 0 ? "pitch-up-octave" : "pitch-down-octave");
            for (var s = 0; s < steps % 12; s++) cmd(semitones > 0 ? "pitch-up" : "pitch-down");
            var after = rangePitches(range);
            for (var i = 0; i < before.length; i++) {
                if (after[i] !== before[i] + semitones) return { error: "MuseScore did not transpose every note (a note out of range?); undo to go back" };
            }
            curScore.selection.clear();
            return { success: true, notes: before.length, message: "Transposed " + before.length + " note(s) by " + semitones + " semitone(s)" };
        })();
    }

    // Copy the notes and rests of one staff and voice over a range of measures (beats allowed) to another
    // staff and/or voice, starting at the same place (or at toMeasure/toBeat). The target's music there is
    // overwritten. Pitches, durations and ties are copied (not tuplets, lyrics or markings), optionally
    // transposed by `semitones`.
    function copyPassage(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange({ startMeasure: params.startMeasure, endMeasure: params.endMeasure, startStaff: 0 });
        if (!range.valid) return range;
        range = applyBeats(range, params);
        if (range.error) return range;
        var fromStaff = params.fromStaff || 0, fromVoice = params.fromVoice || 0;
        var toStaff = params.toStaff !== undefined ? params.toStaff : fromStaff;
        var toVoice = params.toVoice !== undefined ? params.toVoice : fromVoice;
        var shift = params.semitones || 0;
        if (toStaff < 0 || toStaff >= curScore.nstaves || fromStaff < 0 || fromStaff >= curScore.nstaves) return { error: "Invalid staff" };
        if (toStaff === fromStaff && toVoice === fromVoice && !params.toMeasure) return { error: "Source and target are the same" };
        var targetTick = range.startTick;
        if (params.toMeasure) {
            var tm = getMeasure(params.toMeasure);
            if (!tm) return { error: "No measure " + params.toMeasure };
            targetTick = measureStartTick(tm) + Math.round(((params.toBeat || 1) - 1) * beatTicks(tm));
        }

        var items = [];
        var track = fromStaff * 4 + fromVoice;
        for (var m = range.firstMeasure; m; m = m.nextMeasure) {
            for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                if (seg.tick < range.startTick || seg.tick >= range.endTick) continue;
                var el = seg.elementAt(track);
                if (!el || (el.name !== "Chord" && el.name !== "Rest")) continue;
                if (el.tuplet) return { error: "The passage has tuplets, which this copy does not handle" };
                var item = { tick: seg.tick, ticks: el.duration.ticks, rest: el.name === "Rest", pitches: [], tied: [] };
                if (!item.rest) {
                    for (var n = 0; n < el.notes.length; n++) {
                        item.pitches.push(el.notes[n].pitch + shift);
                        item.tied.push(el.notes[n].tieForward ? true : false);
                    }
                }
                items.push(item);
            }
            if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
        }
        if (!items.length) return { error: "Nothing to copy in staff " + fromStaff + ", voice " + (fromVoice + 1) };

        return executeWithUndo(function() {
            var cursor = curScore.newCursor();
            cursor.staffIdx = toStaff;
            cursor.voice = toVoice;
            var offset = targetTick - range.startTick;
            for (var i = 0; i < items.length; i++) {
                var it = items[i];
                cursor.rewindToTick(it.tick + offset);
                if (cursor.tick !== it.tick + offset) throw new Error("Cannot place a note at tick " + (it.tick + offset) + " in voice " + (toVoice + 1) + " (fill that voice with rests first)");
                cursor.setDuration(it.ticks, 1920);
                if (it.rest) cursor.addRest();
                else {
                    cursor.addNote(it.pitches[0], false);
                    for (var p = 1; p < it.pitches.length; p++) {
                        cursor.rewindToTick(it.tick + offset);
                        cursor.addNote(it.pitches[p], true);
                    }
                }
            }
            // ties, now that every chord is written
            var tiedCount = 0;
            for (var j = 0; j < items.length - 1; j++) {
                for (var q = 0; q < items[j].tied.length; q++) {
                    if (!items[j].tied[q]) continue;
                    var c = createCursor({ startTick: items[j].tick + offset, startStaff: toStaff, voice: toVoice });
                    var note = c.element && c.element.notes ? noteWithPitch(c.element, items[j].pitches[q]) : null;
                    if (note && !note.tieForward) {
                        curScore.selection.clear();
                        curScore.selection.select(note, false);
                        cmd("tie");
                        tiedCount++;
                    }
                }
            }
            curScore.selection.clear();
            return { success: true, copied: items.length, ties: tiedCount,
                     message: "Copied " + items.length + " note(s)/rest(s) to staff " + toStaff + ", voice " + (toVoice + 1) };
        });
    }

    // For each measure in the range, the written length of each voice of each staff, compared to the measure's
    // actual length. Voice 1 must fill the measure; voices 2-4 may be absent or partial, never too long.
    function checkMeasures(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange({ startMeasure: params.startMeasure || 1, endMeasure: params.endMeasure || curScore.nmeasures,
                                   startStaff: params.startStaff, endStaff: params.endStaff });
        if (!range.valid) return range;
        var problems = [];
        var irregular = [];
        var index = range.startMeasure;
        for (var m = range.firstMeasure; m; m = m.nextMeasure, index++) {
            var length = measureEndTick(m) - measureStartTick(m);
            var nominal = m.timesigNominal ? m.timesigNominal.numerator * 1920 / m.timesigNominal.denominator : length;
            if (length !== nominal) irregular.push({ measure: index, lengthTicks: length, timeSignatureTicks: nominal });
            for (var s = range.startStaff; s < range.endStaff; s++) {
                for (var v = 0; v < 4; v++) {
                    var total = 0, any = false;
                    for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                        var el = seg.elementAt(s * 4 + v);
                        if (el && (el.name === "Chord" || el.name === "Rest" || el.name === "MeasureRepeat")) {
                            total += el.actualDuration ? el.actualDuration.ticks : 0;
                            any = true;
                        }
                    }
                    if (!any) continue;
                    if (total > length || (v === 0 && total < length)) {
                        problems.push({ measure: index, staff: s, voice: v, writtenTicks: total, measureTicks: length,
                                        problem: total > length ? "too long" : "incomplete" });
                    }
                }
            }
            if (index >= range.endMeasure) break;
        }
        return { success: true, problems: problems, irregularMeasures: irregular,
                 message: problems.length ? problems.length + " problem(s)" : "Every measure checked is complete" };
    }

    // ========================================
    // ORNAMENTS, LINES AND OTHER NOTATION
    // ========================================

    function ornamentSymbols() {
        return { trill: SymId.ornamentTrill, mordent: SymId.ornamentMordent, inverted_mordent: SymId.ornamentShortTrill,
                 turn: SymId.ornamentTurn, inverted_turn: SymId.ornamentTurnInverted };
    }

    // Line spanners: element type and how to set its kind
    function lineSpanners() {
        return {
            trill_line: { type: Element.TRILL, name: "Trill" },
            ottava_8va: { type: Element.OTTAVA, name: "Ottava", ottavaType: 0 },
            ottava_8vb: { type: Element.OTTAVA, name: "Ottava", ottavaType: 1 },
            ottava_15ma: { type: Element.OTTAVA, name: "Ottava", ottavaType: 2 },
            ottava_15mb: { type: Element.OTTAVA, name: "Ottava", ottavaType: 3 },
            pedal: { type: Element.PEDAL, name: "Pedal" },
            rit: { type: Element.GRADUAL_TEMPO_CHANGE, name: "GradualTempoChange", text: "rit." },
            accel: { type: Element.GRADUAL_TEMPO_CHANGE, name: "GradualTempoChange", text: "accel." }
        };
    }

    // Marks on one chord: ornaments, arpeggio, tremolo, breath, caesura, grace notes, "a tempo" text.
    function addChordMark(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure", "mark"]);
        if (!validation.valid) return validation;
        var staff = params.staff || 0, voice = params.voice || 0, mark = params.mark;
        var at = chordRestAt(params.measure, params.beat, staff, voice);
        if (at.error) return at;
        var chord = at.element;
        var needsChord = mark !== "breath" && mark !== "caesura" && mark !== "a_tempo";
        if (needsChord && chord.name !== "Chord") return { error: "There is a rest there, not a note" };
        var orn = ornamentSymbols()[mark];

        if (mark === "acciaccatura" || mark === "appoggiatura") {
            // MuseScore's grace-note commands are their own undo steps: run outside startCmd
            var before = (chord.graceNotes || []).length;
            curScore.selection.clear();
            curScore.selection.select(chord.notes[0], false);
            cmd(mark);
            var again = chordRestAt(params.measure, params.beat, staff, voice).element;
            var graces = again.graceNotes || [];
            if (graces.length <= before) return { error: "MuseScore did not add the grace note" };
            var steps = params.gracePitch !== undefined ? params.gracePitch - chord.notes[0].pitch : 0;
            if (steps) {
                curScore.selection.clear();
                curScore.selection.select(graces[graces.length - 1].notes[0], false);
                for (var s = 0; s < Math.abs(steps); s++) cmd(steps > 0 ? "pitch-up" : "pitch-down");
            }
            curScore.selection.clear();
            return { success: true, message: "Added " + mark + (steps ? " (pitch " + params.gracePitch + ")" : "") };
        }

        return executeWithUndo(function() {
            var el;
            if (orn !== undefined) {
                el = newElement(Element.ORNAMENT);
                el.symbol = orn;
                chord.add(el);
            } else if (mark === "arpeggio" || mark === "arpeggio_up" || mark === "arpeggio_down") {
                el = newElement(Element.ARPEGGIO);
                var ca = curScore.newCursor();
                ca.staffIdx = staff; ca.voice = voice;
                ca.rewindToTick(at.tick);
                ca.add(el);
                if (mark !== "arpeggio") el.arpeggioType = mark === "arpeggio_up" ? 1 : 2;
            } else if (mark === "tremolo_8" || mark === "tremolo_16" || mark === "tremolo_32") {
                el = newElement(Element.TREMOLO_SINGLECHORD);
                var ct = curScore.newCursor();
                ct.staffIdx = staff; ct.voice = voice;
                ct.rewindToTick(at.tick);
                ct.add(el);
                el.tremoloType = mark === "tremolo_8" ? 0 : mark === "tremolo_16" ? 1 : 2;
            } else if (mark === "breath" || mark === "caesura") {
                el = newElement(Element.BREATH);
                el.symbol = mark === "breath" ? SymId.breathMarkComma : SymId.caesura;
                var c = curScore.newCursor();
                c.staffIdx = staff; c.voice = voice;
                c.rewindToTick(at.tick + chord.actualDuration.ticks);
                c.add(el);
            } else if (mark === "a_tempo") {
                el = newElement(Element.SYSTEM_TEXT);
                el.text = "a tempo";
                var c2 = curScore.newCursor();
                c2.staffIdx = staff; c2.voice = voice;
                c2.rewindToTick(at.tick);
                c2.add(el);
            } else {
                return { error: "Unknown mark " + mark };
            }
            return { success: true, message: "Added " + mark };
        });
    }

    // Lines over a range: trill line, 8va/8vb/15ma/15mb, pedal, rit./accel. From the note at the start to
    // the end of the note at the end (endBeat "last" by default).
    function addLine(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["startMeasure", "line"]);
        if (!validation.valid) return validation;
        var spec = lineSpanners()[params.line];
        if (!spec) return { error: "Unknown line " + params.line };
        var staff = params.staff || 0;
        var a = chordRestAt(params.startMeasure, params.startBeat, staff, 0);
        if (a.error) return a;
        var b = chordRestAt(params.endMeasure || params.startMeasure, params.endBeat || "last", staff, 0);
        if (b.error) return b;
        var endTick = b.tick + b.element.actualDuration.ticks;
        if (endTick <= a.tick) return { error: "The line's end must come after its start" };
        var before = spannersOf(spec.name, 0, 1e9, null).length;

        return executeWithUndo(function() {
            var sp = newElement(spec.type);
            sp.spannerTick = fraction(a.tick, 1920);
            sp.spannerTicks = fraction(endTick - a.tick, 1920);
            if (spec.ottavaType !== undefined) sp.ottavaType = spec.ottavaType;
            if (spec.text) { try { sp.beginText = spec.text; } catch (e) {} }
            var cursor = curScore.newCursor();
            cursor.staffIdx = staff;
            cursor.voice = 0;
            cursor.rewindToTick(a.tick);
            cursor.add(sp);
            if (spannersOf(spec.name, 0, 1e9, null).length <= before) throw new Error("MuseScore did not add the line");
            return { success: true, message: "Added " + params.line + " in staff " + staff };
        });
    }

    // Articulation names used by the tools, as SMuFL symbols (the hi-hat ones are MuseScore's palette symbols)
    function articulationSymbols() {
        return {
            half_open: SymId.pictHalfOpen2,
            open: SymId.brassMuteOpen,
            closed: SymId.brassMuteClosed,
            accent: SymId.articAccentAbove,
            marcato: SymId.articMarcatoAbove,
            staccato: SymId.articStaccatoAbove,
            tenuto: SymId.articTenutoAbove,
            staccatissimo: SymId.articStaccatissimoAbove,
            portato: SymId.articTenutoStaccatoAbove,
            accent_staccato: SymId.articAccentStaccatoAbove,
            marcato_staccato: SymId.articMarcatoStaccatoAbove
        };
    }

    function articulationName(symbol) {
        var symbols = articulationSymbols();
        for (var name in symbols) {
            if (symbols[name] === symbol) return name;
        }
        return "symbol " + symbol;
    }

    // Call fn(chord, segment, staff) for each chord starting in the range (beats applied) on the given voices.
    function forEachChord(range, voices, fn) {
        for (var m = range.firstMeasure; m; m = m.nextMeasure) {
            for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                if (seg.tick < range.startTick || seg.tick >= range.endTick) continue;
                for (var s = range.startStaff; s < range.endStaff; s++) {
                    for (var v = 0; v < voices.length; v++) {
                        var el = seg.elementAt(s * 4 + voices[v]);
                        if (el && el.name === "Chord") fn(el, seg, s);
                    }
                }
            }
            if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
        }
    }

    function chordHasPitch(chord, pitches) {
        if (!pitches) return true;
        var notes = chord.notes || [];
        for (var n = 0; n < notes.length; n++) {
            if (pitches.indexOf(notes[n].pitch) !== -1) return true;
        }
        return false;
    }

    // Beam across rests inside a beat group (a dotted quarter in 6/8, 9/8, 12/8; a beat otherwise), as drum
    // charts write them: MuseScore breaks the beam at every rest left on "auto" beaming. A rest is beamed over
    // when beamable notes (shorter than a quarter) come before and after it in the same group. `clear` puts
    // the rests in the range back on "auto".
    function beamOverRests(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        // engraving BeamMode values (types.h: INVALID -1, AUTO, NONE, BEGIN, BEGIN16, BEGIN32, MID, END);
        // the plugin API has no BeamMode enum in 4.7
        var mid = 5, auto = 0;
        var clear = params.clear === true;

        return executeWithUndo(function() {
            var changed = 0;
            for (var m = range.firstMeasure; m; m = m.nextMeasure) {
                var start = measureStartTick(m);
                var sig = m.timesigActual;
                var compound = sig && sig.denominator === 8 && sig.numerator > 3 && sig.numerator % 3 === 0;
                var group = compound ? 720 : beatTicks(m);
                for (var s = range.startStaff; s < range.endStaff; s++) {
                    for (var v = 0; v < 4; v++) {
                        var items = [];
                        for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                            var el = seg.elementAt(s * 4 + v);
                            if (el && (el.name === "Chord" || el.name === "Rest")) items.push({ tick: seg.tick - start, cr: el });
                        }
                        for (var i = 0; i < items.length; i++) {
                            var item = items[i];
                            if (item.cr.name !== "Rest") continue;
                            if (clear) {
                                if (item.cr.beamMode !== auto) { item.cr.beamMode = auto; changed++; }
                                continue;
                            }
                            var g = Math.floor(item.tick / group);
                            var before = false, after = false;
                            for (var b = i - 1; b >= 0 && Math.floor(items[b].tick / group) === g; b--) {
                                if (items[b].cr.name === "Chord") { before = beamable(items[b].cr); break; }
                            }
                            for (var a = i + 1; a < items.length && Math.floor(items[a].tick / group) === g; a++) {
                                if (items[a].cr.name === "Chord") { after = beamable(items[a].cr); break; }
                            }
                            if (before && after && beamable(item.cr) && item.cr.beamMode !== mid) {
                                item.cr.beamMode = mid;
                                changed++;
                            }
                        }
                    }
                }
                if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
            }
            return { success: true, changed: changed,
                     message: (clear ? "Reset beaming of " : "Beamed over ") + changed + " rest(s)" };
        });
    }

    function beamable(chordRest) {
        return chordRest.actualDuration && chordRest.actualDuration.ticks < 480;
    }

    // Add an articulation (e.g. the half-open hi-hat symbol) to every chord in the range that contains one of
    // `pitches` (all chords if none). Chords that already have it are left alone.
    function addArticulation(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        range = applyBeats(range, params);
        if (range.error) return range;
        var symbol = articulationSymbols()[params.symbol || "half_open"];
        if (symbol === undefined) return { error: "Unknown articulation " + params.symbol };
        var pitches = params.pitches && params.pitches.length ? params.pitches : null;
        var voices = params.voices && params.voices.length ? params.voices : [0, 1, 2, 3];

        return executeWithUndo(function() {
            var added = 0;
            forEachChord(range, voices, function(chord) {
                if (!chordHasPitch(chord, pitches)) return;
                var arts = chord.articulations || [];
                for (var a = 0; a < arts.length; a++) {
                    if (arts[a].symbol === symbol) return;
                }
                var art = newElement(Element.ARTICULATION);
                art.symbol = symbol;
                chord.add(art);
                added++;
            });
            return { success: true, added: added, message: "Added '" + (params.symbol || "half_open") + "' to " + added + " chord(s)" };
        });
    }

    // Remove articulations by name (default: the hi-hat symbols) from chords in the range containing `pitches`.
    function removeArticulations(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        range = applyBeats(range, params);
        if (range.error) return range;
        var names = params.symbols && params.symbols.length ? params.symbols : ["half_open", "open", "closed"];
        var symbols = articulationSymbols();
        var wanted = [];
        for (var i = 0; i < names.length; i++) {
            if (symbols[names[i]] === undefined) return { error: "Unknown articulation " + names[i] };
            wanted.push(symbols[names[i]]);
        }
        var pitches = params.pitches && params.pitches.length ? params.pitches : null;

        return executeWithUndo(function() {
            var targets = [];
            forEachChord(range, [0, 1, 2, 3], function(chord) {
                if (!chordHasPitch(chord, pitches)) return;
                var arts = chord.articulations || [];
                for (var a = 0; a < arts.length; a++) {
                    if (wanted.indexOf(arts[a].symbol) !== -1) targets.push(arts[a]);
                }
            });
            for (var t = 0; t < targets.length; t++) removeElement(targets[t]);
            return { success: true, removed: targets.length };
        });
    }

    // List (mode "list") or remove (mode "remove") ghost notes in the range. A chord made only of ghost notes
    // becomes a rest.
    function ghostNotes(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        var pitches = params.pitches && params.pitches.length ? params.pitches : null;
        var found = [];
        forEachChord(range, [0, 1, 2, 3], function(chord, seg, staff) {
            var notes = chord.notes || [];
            var ghosts = [];
            for (var n = 0; n < notes.length; n++) {
                if (notes[n].ghost && (!pitches || pitches.indexOf(notes[n].pitch) !== -1)) ghosts.push(notes[n]);
            }
            if (ghosts.length) found.push({ chord: chord, ghosts: ghosts, all: ghosts.length === notes.length, tick: seg.tick, staff: staff });
        });

        var bars = {};
        var numbers = [];
        for (var f = 0; f < found.length; f++) {
            var m = 1;
            for (var mm = curScore.firstMeasure; mm && measureEndTick(mm) <= found[f].tick; mm = mm.nextMeasure) m++;
            if (!bars[m]) { bars[m] = 0; numbers.push(m); }
            bars[m] += found[f].ghosts.length;
        }
        var count = 0;
        for (var b = 0; b < numbers.length; b++) count += bars[numbers[b]];
        var perBar = [];
        for (var c = 0; c < numbers.length; c++) perBar.push({ measure: numbers[c], ghostNotes: bars[numbers[c]] });
        if (params.mode !== "remove" || !found.length) {
            return { success: true, ghostNotes: count, bars: perBar };
        }

        return executeWithUndo(function() {
            for (var i = 0; i < found.length; i++) {
                if (found[i].all) {
                    removeElement(found[i].chord);
                } else {
                    for (var g = 0; g < found[i].ghosts.length; g++) removeElement(found[i].ghosts[g]);
                }
            }
            return { success: true, removed: count, bars: perBar };
        });
    }

    function isHighlightLine(spanner) {
        return spanner.name === "TextLine" && spanner.autoplace === false && isTranslucent(spanner.lineColor);
    }

    function isNoteHighlight(element) {
        return element.name === "Symbol" && isTranslucent(element.color);
    }

    // Remove what the highlight tools added in a range: bands (addHighlight), note boxes (highlightNotes),
    // marking boxes (highlightMarkings) and boxed labels (addLabel).
    function clearHighlights(params) {
        if (!curScore) return { error: "No score open" };
        var range = measureRange(params);
        if (!range.valid) return range;
        var kinds = params.kinds && params.kinds.length ? params.kinds : ["highlights", "notes", "markings", "labels"];
        var targets = [];
        var removedNotes = 0;
        var clearedMarkings = 0;

        if (kinds.indexOf("highlights") !== -1) {
            var spanners = curScore.spanners || [];
            for (var i = 0; i < spanners.length; i++) {
                var sp = spanners[i];
                var tick = sp.spannerTick ? sp.spannerTick.ticks : -1;
                var staffIdx = Math.floor(sp.track / 4);
                if (tick >= range.startTick && tick < range.endTick &&
                        staffIdx >= range.startStaff && staffIdx < range.endStaff && isHighlightLine(sp)) {
                    targets.push(sp);
                }
            }
        }
        if (kinds.indexOf("labels") !== -1) {
            forEachMarking(range, ["StaffText"], function(ann) {
                if (ann.frameType && !isTranslucent(ann.frameBgColor)) targets.push(ann);
            });
        }

        var result = executeWithUndo(function() {
            for (var t = 0; t < targets.length; t++) {
                removeElement(targets[t]);
            }
            if (kinds.indexOf("notes") !== -1) {
                var seg = range.firstMeasure.firstSegment;
                while (seg && seg.tick < range.endTick) {
                    for (var s = range.startStaff; s < range.endStaff; s++) {
                        for (var v = 0; v < 4; v++) {
                            var el = seg.elementAt(s * 4 + v);
                            if (!el || el.name !== "Chord") continue;
                            var notes = el.notes || [];
                            for (var n = 0; n < notes.length; n++) {
                                var children = notes[n].elements || [];
                                var boxes = [];
                                for (var c = 0; c < children.length; c++) {
                                    if (isNoteHighlight(children[c])) boxes.push(children[c]);
                                }
                                for (var b = 0; b < boxes.length; b++) {
                                    notes[n].remove(boxes[b]);
                                    removedNotes++;
                                }
                            }
                        }
                    }
                    seg = seg.next;
                }
            }
            if (kinds.indexOf("markings") !== -1) {
                forEachMarking(range, ["Dynamic", "StaffText", "SystemText", "Tempo", "Expression"], function(ann) {
                    if (isMarkingHighlight(ann)) {
                        ann.frameType = 0;
                        clearedMarkings++;
                    }
                });
            }
            return { success: true };
        });
        if (result && result.error) return result;

        var removed = targets.length + removedNotes + clearedMarkings;
        return {
            success: true,
            removed: removed,
            message: removed ? "Removed " + targets.length + " band(s)/label(s), " + removedNotes + " note box(es), " +
                               clearedMarkings + " marking highlight(s)" : "Nothing to remove"
        };
    }

    // Experimental, like addVolta: rehearsal marks have no dedicated API, so they go through Cursor.add.
    function addRehearsalMark(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure", "text"]);
        if (!validation.valid) return validation;
        var range = measureRange({ startMeasure: params.measure, startStaff: 0, endStaff: 1 });
        if (!range.valid) return range;

        return executeWithUndo(function() {
            var cursor = createCursor({ startTick: range.startTick, startStaff: 0 });
            var mark = newElement(Element.REHEARSAL_MARK);
            mark.text = params.text;
            cursor.add(mark);
            return { success: true, experimental: true, message: "Rehearsal mark '" + params.text + "' added at measure " + params.measure };
        });
    }

    // Repeat markers and jumps, by the names add_marker takes. A jump's type can't be set from a plugin:
    // MuseScore derives it from jumpTo, playUntil and continueAt, which name the markers' labels (Segno
    // "segno", To Coda "coda", Coda "codab", Fine "fine"), so they are set as MuseScore's palette does.
    function markerKinds() {
        return {
            segno: { marker: MarkerType.SEGNO, name: "Segno" },
            coda: { marker: MarkerType.CODA, name: "Coda" },
            to_coda: { marker: MarkerType.TOCODA, name: "To Coda" },
            to_coda_symbol: { marker: MarkerType.TOCODASYM, name: "To Coda (symbol)" },
            fine: { marker: MarkerType.FINE, name: "Fine" },
            dc: { text: "D.C.", jumpTo: "start", playUntil: "end", continueAt: "" },
            dc_al_fine: { text: "D.C. al Fine", jumpTo: "start", playUntil: "fine", continueAt: "" },
            dc_al_coda: { text: "D.C. al Coda", jumpTo: "start", playUntil: "coda", continueAt: "codab" },
            ds: { text: "D.S.", jumpTo: "segno", playUntil: "end", continueAt: "" },
            ds_al_fine: { text: "D.S. al Fine", jumpTo: "segno", playUntil: "fine", continueAt: "" },
            ds_al_coda: { text: "D.S. al Coda", jumpTo: "segno", playUntil: "coda", continueAt: "codab" }
        };
    }

    // The markers a jump needs that the score doesn't have yet, by name.
    function missingMarkers(kind) {
        var needs = [];
        if (kind.jumpTo === "segno") needs.push({ name: "Segno", types: [MarkerType.SEGNO, MarkerType.VARSEGNO] });
        if (kind.playUntil === "coda") needs.push({ name: "To Coda", types: [MarkerType.TOCODA, MarkerType.TOCODASYM] });
        if (kind.continueAt === "codab") needs.push({ name: "Coda", types: [MarkerType.CODA, MarkerType.VARCODA] });
        if (kind.playUntil === "fine") needs.push({ name: "Fine", types: [MarkerType.FINE] });
        var present = [];
        for (var m = curScore.firstMeasure; m; m = m.nextMeasure) {
            var els = m.elements || [];
            for (var i = 0; i < els.length; i++) {
                if (els[i].type === Element.MARKER) present.push(els[i].markerType);
            }
        }
        var missing = [];
        for (var n = 0; n < needs.length; n++) {
            var found = false;
            for (var t = 0; t < needs[n].types.length; t++) {
                if (present.indexOf(needs[n].types[t]) !== -1) found = true;
            }
            if (!found) missing.push(needs[n].name);
        }
        return missing;
    }

    // params: measure (1-based), marker (a markerKinds name). Segno and Coda belong at the start of the bar,
    // To Coda, Fine and the jumps at its end; MuseScore places each by its type. A marker the bar already has
    // is refused. A jump's reply lists the markers it needs that the score doesn't have yet.
    function addMarker(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure", "marker"]);
        if (!validation.valid) return validation;
        var kind = markerKinds()[params.marker];
        if (!kind) return { error: "Unknown marker '" + params.marker + "'" };
        var range = measureRange({ startMeasure: params.measure, startStaff: 0, endStaff: 1 });
        if (!range.valid) return range;

        var isJump = kind.marker === undefined;
        var els = range.firstMeasure.elements || [];
        for (var i = 0; i < els.length; i++) {
            var same = isJump
                ? els[i].type === Element.JUMP && els[i].jumpTo === kind.jumpTo && els[i].playUntil === kind.playUntil
                  && els[i].continueAt === kind.continueAt
                : els[i].type === Element.MARKER && els[i].markerType === kind.marker;
            if (same) return { error: "Measure " + params.measure + " already has a " + (isJump ? kind.text : kind.name) };
        }

        var result = executeWithUndo(function() {
            var cursor = createCursor({ startTick: range.startTick, startStaff: 0 });
            cursor.track = 0;
            var e;
            if (isJump) {
                e = newElement(Element.JUMP);
                e.text = kind.text;
                e.jumpTo = kind.jumpTo;
                e.playUntil = kind.playUntil;
                e.continueAt = kind.continueAt;
            } else {
                e = newElement(Element.MARKER);
                e.markerType = kind.marker;
            }
            cursor.add(e);
            return { success: true, added: e.subtypeName() };
        });
        if (!result || result.error) return result;
        result.message = "Added " + result.added + " at measure " + params.measure;
        if (isJump) {
            result.missing = missingMarkers(kind);
            if (result.missing.length) {
                result.warning = kind.text + " needs " + result.missing.join(", ")
                    + ", which the score doesn't have yet: add them with add_marker, or ask the user where they go.";
            }
        }
        return result;
    }

    // Where a chord symbol at a measure and beat (1-based, fractions allowed) on a staff goes: the chord
    // symbol already there, if any, and whether a new one can be added. MuseScore holds chord symbols on beats
    // where no note starts (inside a half note) on segments of their own, but a plugin's cursor only stops
    // where a note or rest starts, so a new one can only go there. noPlace says so, with the beats that have one.
    function chordSymbolPlace(measure, beat, staff) {
        var range = measureRange({ startMeasure: measure, startStaff: staff, endStaff: staff + 1 });
        if (!range.valid) return range;
        range = applyBeats(range, { startBeat: beat });
        if (range.error) return range;

        var m = range.firstMeasure;
        var start = measureStartTick(m);
        var end = measureEndTick(m);
        var beatLength = beatTicks(m);
        var beats = [], canAdd = false, harmony = null;
        for (var seg = m.firstSegment; seg && seg.tick < end; seg = seg.next) {
            if (seg.tick === range.startTick) {
                var anns = seg.annotations || [];
                for (var a = 0; a < anns.length; a++) {
                    if (anns[a].name === "Harmony" && Math.floor(anns[a].track / 4) === staff) harmony = anns[a];
                }
            }
            var hasChordRest = false;
            for (var v = 0; v < 4; v++) {
                var el = seg.elementAt(staff * 4 + v);
                if (el && (el.name === "Chord" || el.name === "Rest")) hasChordRest = true;
            }
            if (!hasChordRest) continue;
            var label = Math.round((1 + (seg.tick - start) / beatLength) * 100) / 100;
            if (beats.indexOf(label) === -1) beats.push(label);
            if (seg.tick === range.startTick) canAdd = true;
        }
        return {
            valid: true, tick: range.startTick, harmony: harmony, canAdd: canAdd,
            noPlace: "No note or rest starts on beat " + beat + " of measure " + measure + " (staff " + staff + "), and a "
                + "plugin can only add a chord symbol where one does: notes or rests start on "
                + (beats.length === 1 ? "beat " : "beats ") + beats.join(", ")
                + ". The user can add it there in MuseScore by hand."
        };
    }

    // The text is set after the chord symbol is added: setting it on a new, unattached Harmony crashes
    // MuseScore 4.7 (it parses the name against the score's style).
    function addChordSymbolAt(tick, staff, text) {
        var cursor = createCursor({ startTick: tick, startStaff: staff });
        var harmony = newElement(Element.HARMONY);
        cursor.add(harmony);
        harmony.text = text;
        return harmony;
    }

    // params: measure, beat (default 1), chord, staff (default 0). Changes the chord symbol on that beat, or
    // adds one. MuseScore parses the name as it does when typed (e.g. "Bb7", "F#m7b5", "C/E").
    function setChordSymbol(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure", "chord"]);
        if (!validation.valid) return validation;
        var beat = params.beat || 1, staff = params.staff || 0;
        var place = chordSymbolPlace(params.measure, beat, staff);
        if (!place.valid) return place;
        if (!place.harmony && !place.canAdd) return { error: place.noPlace };

        return executeWithUndo(function() {
            var where = " on beat " + beat + " of measure " + params.measure;
            if (place.harmony) {
                var old = String(place.harmony.text || "");
                place.harmony.text = params.chord;
                return { success: true, chord: place.harmony.text, replaced: old || "(name not readable)",
                         message: "Changed " + (old || "the chord symbol") + " to " + place.harmony.text + where };
            }
            var harmony = addChordSymbolAt(place.tick, staff, params.chord);
            return { success: true, chord: harmony.text, message: "Added " + harmony.text + where };
        });
    }

    // params: measure, beat (default 1), toMeasure, toBeat (default 1), staff (default 0). There is no way
    // to move a chord symbol to another tick, so it is deleted and added again with the same name. A chord
    // symbol imported from MusicXML has no readable name until the score is saved, closed and opened again
    // (MuseScore fills in the name only when it loads the file), so it is
    // refused; so is a target beat that already has one.
    function moveChordSymbol(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure", "toMeasure"]);
        if (!validation.valid) return validation;
        var beat = params.beat || 1, toBeat = params.toBeat || 1, staff = params.staff || 0;
        var from = chordSymbolPlace(params.measure, beat, staff);
        if (!from.valid) return from;
        var where = "beat " + beat + " of measure " + params.measure;
        if (!from.harmony) return { error: "There is no chord symbol on " + where + " (staff " + staff + ")" };
        var text = String(from.harmony.text || "");
        if (!text) {
            return { error: "The chord symbol on " + where + " has no readable name: it was imported from MusicXML "
                + "and becomes readable only after the score is saved, closed and opened again (saving alone is not "
                + "enough). Ask the user for its name, then set it "
                + "at the new place with set_chord_symbol and remove this one with remove_annotations "
                + "(kinds chord_symbols, this measure and beat " + beat + ")." };
        }
        var to = chordSymbolPlace(params.toMeasure, toBeat, staff);
        if (!to.valid) return to;
        var toWhere = "beat " + toBeat + " of measure " + params.toMeasure;
        if (to.harmony) {
            return { error: "There is already a chord symbol (" + (to.harmony.text || "name not readable") + ") on "
                + toWhere + ": change it with set_chord_symbol" };
        }
        if (!to.canAdd) return { error: to.noPlace };

        return executeWithUndo(function() {
            removeElement(from.harmony);
            var harmony = addChordSymbolAt(to.tick, staff, text);
            return { success: true, chord: harmony.text, message: "Moved " + harmony.text + " from " + where + " to " + toWhere };
        });
    }

    function breakTypes() {
        return { line: LayoutBreak.LINE, page: LayoutBreak.PAGE, section: LayoutBreak.SECTION };
    }

    // The layout breaks on a measure, optionally only those of one type
    function breaksOn(measure, type) {
        var found = [];
        var els = measure.elements || [];
        for (var i = 0; i < els.length; i++) {
            if (els[i].type === Element.LAYOUT_BREAK && (type === undefined || els[i].layoutBreakType === type)) {
                found.push(els[i]);
            }
        }
        return found;
    }

    // params: measure (1-based), kind ("line", "page" or "section"; default "line"). The break goes at the end
    // of the measure, as from the palette. A break of that kind the measure already has is refused.
    function addBreak(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure"]);
        if (!validation.valid) return validation;
        var kind = params.kind || "line";
        var type = breakTypes()[kind];
        if (type === undefined) return { error: "Unknown break '" + kind + "'" };
        var range = measureRange({ startMeasure: params.measure, startStaff: 0, endStaff: 1 });
        if (!range.valid) return range;
        var existing = breaksOn(range.firstMeasure, type);
        if (existing.length) {
            return { error: "Measure " + params.measure + " already has a " + existing[0].subtypeName() };
        }

        var result = executeWithUndo(function() {
            var lb = newElement(Element.LAYOUT_BREAK);
            lb.layoutBreakType = type;  // before adding: the measure takes its break flags from the type
            range.firstMeasure.add(lb);
            return { success: true };
        });
        if (!result || result.error) return result;
        var added = breaksOn(range.firstMeasure, type);
        if (!added.length) return { error: "MuseScore did not add the break to measure " + params.measure };
        result.added = added[0].subtypeName();
        result.message = "Added a " + result.added + " at the end of measure " + params.measure;
        return result;
    }

    // The systems the measures in a range stand on, as laid out now: [{firstMeasure, lastMeasure}], measures
    // by position. Measures inside a multi-measure rest have no system of their own and are left out.
    function systemsOf(range) {
        var systems = [], current = null, key = null, position = 0;
        for (var m = curScore.firstMeasure; m; m = m.nextMeasure) {
            position++;
            if (position < range.startMeasure) continue;
            if (position > range.endMeasure) break;
            var system = m.parent;
            if (!system || system.name !== "System" || !m.pagePos) continue;
            var page = system.parent && system.parent.name === "Page" ? system.parent.pagenumber : 0;
            var here = page + ":" + Math.round(m.pagePos.y * 10);
            if (here !== key) {
                current = { firstMeasure: position, lastMeasure: position };
                systems.push(current);
                key = here;
            } else {
                current.lastMeasure = position;
            }
        }
        return systems;
    }

    // params: startMeasure, endMeasure (1-based, inclusive), perSystem, method ("locks", the default, or
    // "breaks"). Lays out the range perSystem measures to a system:
    // - "locks": system locks, as Format > Measures per system makes them; the systems keep their measures
    //   when measures before them change.
    // - "breaks": a system break after every perSystem measures (none after the score's last measure).
    // Either way the range's system breaks and the system locks there are removed first, so the result is exactly
    // perSystem measures to a system; perSystem 0 only removes them, back to MuseScore's own layout. Page and
    // section breaks stay. The reply gives the systems as laid out afterwards.
    function setMeasuresPerSystem(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["startMeasure", "perSystem"]);
        if (!validation.valid) return validation;
        var range = measureRange(params);
        if (!range.valid) return range;
        var n = params.perSystem;
        var method = params.method || "locks";
        if (method !== "locks" && method !== "breaks") return { error: "Unknown method '" + method + "'" };
        if (n < 0) return { error: "perSystem must be 0 or more" };

        // addRemoveSystemLocks acts on the selected measures, and only sees a selection made before the undo
        // step starts. A range ending at the score's end tick leaves the last measure out, so it ends past it.
        var selectEnd = range.lastMeasure.nextMeasure ? range.endTick : range.lastMeasure.lastSegment.tick + 1;
        curScore.selection.selectRange(range.startTick, selectEnd, 0, curScore.nstaves);
        var result = executeWithUndo(function() {
            var removed = 0;
            var measures = [];
            for (var m = range.firstMeasure; m; m = m.nextMeasure) {
                measures.push(m);
                if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
            }
            for (var i = 0; i < measures.length; i++) {
                var lines = breaksOn(measures[i], LayoutBreak.LINE);
                for (var b = 0; b < lines.length; b++) {
                    measures[i].remove(lines[b]);
                    removed++;
                }
            }
            // With lock false, the locks in the selection are removed, then one is added every n measures
            curScore.addRemoveSystemLocks(method === "locks" ? n : 0, false);
            curScore.selection.clear();
            if (method === "breaks" && n > 0) {
                for (var j = n - 1; j < measures.length; j += n) {
                    if (!measures[j].nextMeasure) break;
                    var lb = newElement(Element.LAYOUT_BREAK);
                    lb.layoutBreakType = LayoutBreak.LINE;
                    measures[j].add(lb);
                }
            }
            return { success: true, removed_breaks: removed };
        });
        if (!result || result.error) return result;
        result.systems = systemsOf(range);
        return result;
    }

    // The kind of an element, by the names find_elements and remove_annotations use; "" for other elements.
    // Texts and labels are staff or expression texts, labels being the boxed ones (add_label).
    function elementKind(e) {
        if (e.type === Element.MARKER) return "markers";
        if (e.type === Element.JUMP) return "jumps";
        switch (e.name) {
            case "Harmony": return "chord_symbols";
            case "RehearsalMark": return "rehearsal_marks";
            case "Tempo": case "TempoText": return "tempo";
            case "StaffText": case "Expression":
                return e.frameType && !isTranslucent(e.frameBgColor) ? "labels" : "texts";
        }
        return "";
    }

    function elementText(e) {
        if (e.type === Element.MARKER) return e.subtypeName();
        return String(e.text || "").replace(/<[^>]*>/g, "");
    }

    // The elements of the given kinds in a range of measures and staves, optionally only on one beat or with a
    // text containing (or, with exact, equal to) `contains`: [{element, measure (position), beat, staff, kind,
    // text}]. Markers and jumps belong to the measure; they are found on every staff range that holds staff 0
    // and have no beat.
    function matchingElements(params) {
        var range = measureRange(params);
        if (!range.valid) return range;
        var kinds = params.kinds && params.kinds.length ? params.kinds
            : ["chord_symbols", "markers", "jumps", "texts", "labels", "rehearsal_marks", "tempo"];
        var contains = params.contains || "";
        var exact = params.exact === true;
        var found = [];
        function keep(e, kind, text) {
            if (kinds.indexOf(kind) === -1) return false;
            if (contains && (exact ? text !== contains : text.indexOf(contains) === -1)) return false;
            return true;
        }
        var position = params.startMeasure;
        for (var m = range.firstMeasure; m; m = m.nextMeasure, position++) {
            var start = measureStartTick(m), end = measureEndTick(m), beatLength = beatTicks(m);
            var els = m.elements || [];
            if (range.startStaff === 0) {
                for (var i = 0; i < els.length; i++) {
                    var kind = elementKind(els[i]);
                    if (kind && keep(els[i], kind, elementText(els[i]))) {
                        found.push({ element: els[i], measure: position, staff: 0, kind: kind, text: elementText(els[i]) });
                    }
                }
            }
            for (var seg = m.firstSegment; seg && seg.tick < end; seg = seg.next) {
                var beat = Math.round((1 + (seg.tick - start) / beatLength) * 100) / 100;
                if (params.beat && beat !== params.beat) continue;
                var anns = seg.annotations || [];
                for (var a = 0; a < anns.length; a++) {
                    var staff = Math.floor(anns[a].track / 4);
                    if (staff < range.startStaff || staff >= range.endStaff) continue;
                    var k = elementKind(anns[a]);
                    var text = elementText(anns[a]);
                    if (k && keep(anns[a], k, text)) {
                        found.push({ element: anns[a], measure: position, beat: beat, staff: staff, kind: k, text: text });
                    }
                }
            }
            if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
        }
        return found;
    }

    // What find_elements reports about an element: where it is and the properties set_properties changes, as
    // the element has them now (its own value, or its style's).
    function describeElement(f) {
        var e = f.element;
        var d = { measure: f.measure, staff: f.staff, kind: f.kind, text: f.text };
        if (f.beat !== undefined) d.beat = f.beat;
        d.placement = e.placement === Placement.BELOW ? "below" : "above";
        var align = e.align;
        d.align = align && align.length ? (["left", "right", "center"][align[0]] || String(align[0])) : null;
        d.fontSize = e.fontSize;
        d.offset = e.offset ? [Math.round(e.offset.x * 100) / 100, Math.round(e.offset.y * 100) / 100] : null;
        d.autoplace = e.autoplace;
        return d;
    }

    // params: startMeasure, endMeasure, startStaff, endStaff, kinds, beat, contains, exact
    function findElements(params) {
        if (!curScore) return { error: "No score open" };
        var found = matchingElements(params);
        if (found.error) return found;
        var elements = [];
        for (var i = 0; i < found.length; i++) elements.push(describeElement(found[i]));
        return { success: true, count: elements.length, elements: elements };
    }

    // params: the selection findElements takes, and what to change: placement ("above"/"below"), align
    // ("left"/"center"/"right"), fontSize (points), offset ([x, y] in staff spaces, replacing the current one),
    // moveBy ([dx, dy] in staff spaces, added to the current offset; y grows downwards) and reset (names of
    // these properties to put back to the style's value). The reply lists the elements as they are afterwards.
    function setProperties(params) {
        if (!curScore) return { error: "No score open" };
        var changes = ["placement", "align", "fontSize", "offset", "moveBy", "reset"];
        var any = false;
        for (var c = 0; c < changes.length; c++) if (params[changes[c]] !== undefined && params[changes[c]] !== null) any = true;
        if (!any) return { error: "Nothing to change: give placement, align, fontSize, offset, moveBy or reset" };
        if (params.align && ["left", "center", "right"].indexOf(params.align) === -1) {
            return { error: "Unknown align '" + params.align + "' (left, center or right)" };
        }
        var found = matchingElements(params);
        if (found.error) return found;
        if (!found.length) return { error: "No elements match; check them with find_elements" };

        // The plugin reads align as [h, v] (internal values) but writes it as an Align bitmask
        var hAlign = { left: Align.LEFT, right: Align.RIGHT, center: Align.HCENTER };
        var vAlign = [Align.TOP, Align.VCENTER, Align.BOTTOM, Align.BASELINE];
        var reset = params.reset || [];
        var result = executeWithUndo(function() {
            for (var i = 0; i < found.length; i++) {
                var e = found[i].element;
                if (params.placement) e.placement = params.placement === "below" ? Placement.BELOW : Placement.ABOVE;
                if (params.align) {
                    var current = e.align;
                    var v = current && current.length > 1 ? vAlign[current[1]] : Align.BASELINE;
                    e.align = hAlign[params.align] | v;
                }
                if (params.fontSize) e.fontSize = params.fontSize;
                if (params.offset) e.offset = Qt.point(params.offset[0], params.offset[1]);
                if (params.moveBy) {
                    var o = e.offset || { x: 0, y: 0 };
                    e.offset = Qt.point(o.x + params.moveBy[0], o.y + params.moveBy[1]);
                }
                for (var r = 0; r < reset.length; r++) {
                    var name = reset[r] === "moveBy" ? "offset" : reset[r];
                    if (["placement", "align", "fontSize", "offset"].indexOf(name) !== -1) e[name] = undefined;
                }
            }
            return { success: true };
        });
        if (!result || result.error) return result;
        var elements = [];
        for (var j = 0; j < found.length; j++) elements.push(describeElement(found[j]));
        return { success: true, count: elements.length, elements: elements };
    }

    // params: startMeasure, endMeasure (inclusive), stretch (1 is MuseScore's own width, 1.5 half as wide again;
    // more than 0). Sets each measure's layout stretch, as Format > Stretch does.
    function setMeasureStretch(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["startMeasure", "stretch"]);
        if (!validation.valid) return validation;
        if (!(params.stretch > 0)) return { error: "stretch must be more than 0" };
        var range = measureRange(params);
        if (!range.valid) return range;

        var result = executeWithUndo(function() {
            for (var m = range.firstMeasure; m; m = m.nextMeasure) {
                m.userStretch = params.stretch;
                if (measureStartTick(m) >= measureStartTick(range.lastMeasure)) break;
            }
            return { success: true };
        });
        if (!result || result.error) return result;
        var measures = [], position = range.startMeasure;
        for (var mm = range.firstMeasure; mm; mm = mm.nextMeasure, position++) {
            measures.push({ measure: position, stretch: mm.userStretch });
            if (measureStartTick(mm) >= measureStartTick(range.lastMeasure)) break;
        }
        return { success: true, measures: measures };
    }

    // Bar counts of the sections, e.g. "2x4+2". mode "label" (default, the user's choice) writes the count in
    // parentheses in the measure's rehearsal mark: "Chorus 1 (2x4)", placed and spaced by MuseScore with the label. mode "beside" adds a staff text right of the rehearsal mark, at
    // the mark's height: its autoplace is off and its offset is set from the mark's laid-out position, so it
    // stays level with the label wherever the system starts and other texts don't push it around.
    // counts: [{measure, text}]. Counts added before at those measures, in either form (a "(...)" count at the
    // end of the label, bold staff texts made only of digits, "x" and "+"), are replaced; clear: true only
    // removes them. clearAll: true first removes such staff texts anywhere on the first staff (counts left on
    // other bars by earlier edits).
    function addSectionCounts(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["counts"]);
        if (!validation.valid) return validation;
        var color = params.color || "#d62728";
        var fontSize = params.fontSize || 12;
        var gap = params.gap !== undefined ? params.gap : 0.8;  // spaces between the label's box and the count
        var inLabel = (params.mode || "label") === "label";

        return executeWithUndo(function() {
            var placed = [], skipped = [], removed = 0, labelled = [];
            if (params.clearAll) {
                var stale = [];
                for (var sm = curScore.firstMeasure; sm; sm = sm.nextMeasure) {
                    for (var ss = sm.firstSegment; ss; ss = ss.nextInMeasure) {
                        var anns = ss.annotations || [];
                        for (var sa = 0; sa < anns.length; sa++) {
                            if (Math.floor(anns[sa].track / 4) === 0 && isSectionCount(anns[sa])) stale.push(anns[sa]);
                        }
                    }
                }
                for (var st = 0; st < stale.length; st++) removeElement(stale[st]);
                removed += stale.length;
            }
            var minTick = -1, maxTick = 0;
            for (var i = 0; i < params.counts.length; i++) {
                var c = params.counts[i];
                var m = getMeasure(c.measure);
                if (!m) { skipped.push({ measure: c.measure, reason: "no such measure" }); continue; }
                var start = measureStartTick(m), end = measureEndTick(m);
                var mark = null, old = [];
                for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                    var annotations = seg.annotations || [];
                    for (var a = 0; a < annotations.length; a++) {
                        var ann = annotations[a];
                        if (Math.floor(ann.track / 4) !== 0) continue;
                        if (ann.name === "RehearsalMark" && !mark) mark = ann;
                        if (isSectionCount(ann)) old.push(ann);
                    }
                }
                for (var o = 0; o < old.length; o++) removeElement(old[o]);
                removed += old.length;
                if (mark) {
                    var base = labelWithoutCount(mark.text);
                    if (base !== String(mark.text)) { mark.text = base; removed++; }
                }
                if (params.clear) continue;
                if (inLabel) {
                    if (!mark) { skipped.push({ measure: c.measure, reason: "no section label" }); continue; }
                    mark.text = labelWithoutCount(mark.text) + " (" + countText(c.text) + ")";
                    labelled.push(c.measure);
                    continue;
                }

                var cursor = createCursor({ startTick: start, startStaff: 0 });
                var text = newElement(Element.STAFF_TEXT);
                text.text = countText(c.text);
                text.fontSize = fontSize;
                text.fontStyle = 1;  // bold
                text.color = color;
                text.placement = 0;  // above
                if (mark) text.autoplace = false;
                cursor.add(text);
                placed.push({ measure: c.measure, text: text, mark: mark });
                if (minTick < 0 || start < minTick) minTick = start;
                if (end > maxTick) maxTick = end;
            }
            if (placed.length) {
                curScore.doLayout(fraction(minTick, 1920), fraction(maxTick, 1920));
                for (var j = 0; j < placed.length; j++) {
                    var p = placed[j];
                    if (!p.mark) continue;
                    var mp = p.mark.pagePos, mb = p.mark.bbox, tp = p.text.pagePos, tb = p.text.bbox;
                    var dx = (mp.x + mb.x + mb.width + gap) - (tp.x + tb.x);
                    var dy = (mp.y + mb.y + mb.height / 2) - (tp.y + tb.y + tb.height / 2);
                    // Clear what is already there: past texts (e.g. the tempo) to the right, above notes and
                    // symbols (e.g. hi-hat signs at that height)
                    var obstacles = countObstacles(p.measure, p.text, p.mark);
                    for (var tries = 0; tries < 12; tries++) {
                        var box = { x0: tp.x + tb.x + dx, x1: tp.x + tb.x + tb.width + dx,
                                    y0: tp.y + tb.y + dy, y1: tp.y + tb.y + tb.height + dy };
                        var hit = null;
                        for (var h = 0; h < obstacles.length && !hit; h++) {
                            var ob = obstacles[h];
                            if (ob.x0 < box.x1 && ob.x1 > box.x0 && ob.y0 < box.y1 && ob.y1 > box.y0) hit = ob;
                        }
                        if (!hit) break;
                        if (hit.text) dx += hit.x1 + gap - box.x0;
                        else dy -= box.y1 - (hit.y0 - 0.3);
                    }
                    var off = p.text.offset;
                    p.text.offset = Qt.point(off.x + dx, off.y + dy);
                    // Autoplace stays off: turned back on, MuseScore pushed counts into the notes. So the count is
                    // not part of the system's outline and the system above isn't kept clear of it: mode "label"
                    // has no such problem.
                }
            }
            var noLabel = [];
            for (var k = 0; k < placed.length; k++) if (!placed[k].mark) noLabel.push(placed[k].measure);
            var added = placed.length + labelled.length;
            var result = { success: true, added: added, removed: removed,
                           message: params.clear ? "Removed " + removed + " count(s)" : "Added " + added + " count(s)" };
            if (noLabel.length) result.withoutSectionLabel = noLabel;
            if (skipped.length) result.skipped = skipped;
            return result;
        });
    }

    // Laid-out boxes (page coordinates, spaces) near a section count on staff 1: texts in its measure and the
    // next one (text: true), and the notes and articulations of their chords.
    function countObstacles(measureNumber, self, mark) {
        var out = [];
        function add(el, isText) {
            if (!el || sameElement(el, self) || sameElement(el, mark)) return;
            var pp = el.pagePos, bb = el.bbox;
            if (!bb || bb.width <= 0 || bb.height <= 0) return;
            out.push({ x0: pp.x + bb.x, x1: pp.x + bb.x + bb.width, y0: pp.y + bb.y, y1: pp.y + bb.y + bb.height, text: isText });
        }
        var m = getMeasure(measureNumber);
        for (var n = 0; m && n < 2; n++, m = m.nextMeasure) {
            for (var seg = m.firstSegment; seg; seg = seg.nextInMeasure) {
                var annotations = seg.annotations || [];
                for (var a = 0; a < annotations.length; a++) {
                    if (Math.floor(annotations[a].track / 4) === 0) add(annotations[a], true);
                }
                for (var v = 0; v < 4; v++) {
                    var el = seg.elementAt(v);
                    if (!el || el.name !== "Chord") continue;
                    var notes = el.notes || [];
                    for (var k = 0; k < notes.length; k++) add(notes[k], false);
                    var arts = el.articulations || [];
                    for (var r = 0; r < arts.length; r++) add(arts[r], false);
                }
            }
        }
        return out;
    }

    function sameElement(a, b) {
        if (!a || !b) return false;
        return typeof a.is === "function" ? a.is(b) : a === b;
    }

    // A rehearsal mark's text without a trailing bar count in parentheses ("Chorus 1 (2x4)" -> "Chorus 1")
    function labelWithoutCount(text) {
        return String(text || "").replace(/\s*\((?:<[^>]*>)*[0-9][0-9x+ ]*(?:<[^>]*>)*\)\s*$/, "");
    }

    // A count as written: "2x4+2" (brackets around it are dropped: the label mode adds its own)
    function countText(text) {
        return String(text).replace(/^\s*\(\s*/, "").replace(/\s*\)\s*$/, "");
    }

    function isSectionCount(el) {
        if (el.name !== "StaffText" || el.frameType) return false;
        var plain = String(el.text || "").replace(/<[^>]*>/g, "").trim();
        return /^\(?\s*[0-9][0-9x+ ]*\)?$/.test(plain) && (el.fontStyle & 1) === 1;
    }

    // ========================================
    // SCORE FILES & PARTS
    // ========================================

    // staff index -> Part, from each part's track range (4 tracks per staff, endTrack exclusive)
    function staffParts() {
        var map = {};
        var parts = curScore.parts || [];
        for (var p = 0; p < parts.length; p++) {
            var part = parts[p];
            for (var s = Math.floor(part.startTrack / 4); s < Math.ceil(part.endTrack / 4); s++) {
                map[s] = part;
            }
        }
        return map;
    }

    function isDrumPart(part) {
        if (part.hasDrumStaff) return true;
        return (part.instrumentId || "").indexOf("drum.") === 0;
    }

    function scoreFileInfo() {
        if (!curScore) return { error: "No score open" };
        return {
            success: true,
            scoreId: curScore.metaTag("mcpScoreId") || "",
            scoreName: curScore.scoreName || "",
            title: curScore.title || "",
            numMeasures: curScore.nmeasures,
            numStaves: curScore.nstaves
        };
    }

    // The plugin API does not expose a score's file path. The server finds the file by an ID stored in the
    // score's metadata: give the open score one (a new one with renew, e.g. for a copy of another score).
    function ensureScoreId(params) {
        if (!curScore) return { error: "No score open" };
        var id = curScore.metaTag("mcpScoreId");
        if (id && !(params && params.renew)) return { success: true, scoreId: id, created: false };
        id = "mcp-" + Date.now().toString(36) + "-" + Math.floor(Math.random() * 2176782336).toString(36);
        curScore.startCmd();
        curScore.setMetaTag("mcpScoreId", id);
        curScore.endCmd();
        return { success: true, scoreId: id, created: true };
    }

    function saveScore() {
        if (!curScore) return { error: "No score open" };
        cmd("file-save");
        return { success: true, message: "Score saved" };
    }

    // Export a copy without saving the score (no Save dialog, no corruption check). writeScore() works for
    // export formats such as MusicXML (.mxl) but not for MuseScore's own .mscz/.mscx in 4.7.
    function exportScore(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["path"]);
        if (!validation.valid) return validation;
        var ext = params.path.split(".").pop().toLowerCase();
        if (ext === "mscz" || ext === "mscx") return { error: "MuseScore files cannot be exported from a plugin; use .mxl" };
        if (!writeScore(curScore, params.path, ext)) return { error: "MuseScore could not export " + params.path };
        return { success: true, path: params.path };
    }

    function openedScoreResult(opened, path) {
        if (!opened || !curScore) return { error: "MuseScore could not open " + path };
        selectionState = { startStaff: 0, endStaff: 1, startTick: 0, elements: {} };
        return {
            success: true,
            path: path,
            scoreName: curScore.scoreName || "",
            numMeasures: curScore.nmeasures,
            numStaves: curScore.nstaves
        };
    }

    function openScore(params) {
        var validation = validateParams(params, ["path"]);
        if (!validation.valid) return validation;
        return openedScoreResult(readScore(params.path), params.path);
    }

    // Close the current score and open `path` in its place (MuseScore 4 would open a second score in a new
    // window, out of the plugin's reach). Save first: closing a modified score would show a dialog.
    // If `path` cannot be opened, `fallbackPath` (usually the score just closed) is opened again.
    function reopenScore(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["path"]);
        if (!validation.valid) return validation;
        closeScore(curScore);
        var opened = readScore(params.path);
        if (!opened && params.fallbackPath) {
            var restored = readScore(params.fallbackPath);
            return { error: "MuseScore could not open " + params.path + (restored ? "; reopened " + params.fallbackPath : "") };
        }
        return openedScoreResult(opened, params.path);
    }

    // Remove every part that has none of the given staves (MuseScore 4.7+).
    function removeParts(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["keepStaves"]);
        if (!validation.valid) return validation;
        if (typeof curScore.removeParts !== "function") {
            return { error: "This MuseScore version cannot remove instruments from a plugin (needs 4.7+). Remove them in the Instruments panel." };
        }

        var parts = curScore.parts;
        var remove = [];
        var kept = [];
        for (var p = 0; p < parts.length; p++) {
            var part = parts[p];
            var keep = false;
            for (var s = Math.floor(part.startTrack / 4); s < Math.ceil(part.endTrack / 4); s++) {
                if (params.keepStaves.indexOf(s) !== -1) keep = true;
            }
            if (keep) kept.push(part.longName || part.partName || ""); else remove.push(part);
        }
        if (kept.length === 0) return { error: "None of the staves " + params.keepStaves.join(", ") + " exist" };

        return executeWithUndo(function() {
            curScore.removeParts(remove);
            return { success: true, removed: remove.length, kept: kept, numStaves: curScore.nstaves };
        });
    }

    // ========================================
    // MEASURE NUMBERS
    // ========================================

    // Displayed measure numbers, by position (index 0 = measure 1), following MuseScore's layout rule:
    // add each measure's "add to measure number" offset, then count it unless it is excluded.
    function displayedNumbers() {
        var numbers = [];
        var count = 0;
        for (var m = curScore.firstMeasure; m; m = m.nextMeasure) {
            count += m.noOffset || 0;
            numbers.push(count + 1);
            if (!m.irregular) count++;
        }
        return numbers;
    }

    // The printed numbers and which measures are left out of the count, by position: the server
    // turns the bar numbers users give into positions with them.
    function barNumbers() {
        if (!curScore) return { error: "No score open" };
        var excluded = [];
        // Each measure's start and beat length, so the server can name the bar and beat of a tick
        var startTicks = [];
        var beats = [];
        for (var m = curScore.firstMeasure; m; m = m.nextMeasure) {
            excluded.push(!!m.irregular);
            startTicks.push(measureStartTick(m));
            beats.push(beatTicks(m));
        }
        return { success: true, numbers: displayedNumbers(), excluded: excluded, startTicks: startTicks, beatTicks: beats };
    }

    // Set "Add to measure number" and/or "Exclude from measure count" on one measure.
    function setMeasureNumbering(params) {
        if (!curScore) return { error: "No score open" };
        var validation = validateParams(params, ["measure"]);
        if (!validation.valid) return validation;
        var m = getMeasure(params.measure);
        if (!m) return { error: "Invalid measure number " + params.measure };

        return executeWithUndo(function() {
            if (params.addToNumber !== undefined && params.addToNumber !== null) m.noOffset = params.addToNumber;
            if (params.excludeFromCount !== undefined && params.excludeFromCount !== null) m.irregular = params.excludeFromCount;
            return { success: true, displayedNumber: displayedNumbers()[params.measure - 1],
                     message: "Measure " + params.measure + " now shows number " + displayedNumbers()[params.measure - 1] };
        });
    }

    // Number measures as they are played: after a passage between repeat barlines played N times, the next
    // measure's offset is (N - 1) x the passage length. Every other measure's offset is reset to 0, so the
    // result does not depend on earlier runs. Optional `exclude` lists measures to leave out of the count.
    // Voltas are not taken into account (they are reported).
    function numberAsPlayed(params) {
        if (!curScore) return { error: "No score open" };
        params = params || {};
        var first = curScore.firstMeasure;
        if (first && typeof first.repeatEnd === "undefined") {
            return { error: "Reading repeat barlines needs MuseScore 4.6 or newer" };
        }

        var measures = [];
        for (var m = first; m; m = m.nextMeasure) measures.push(m);
        var offsets = [];
        for (var i = 0; i < measures.length; i++) offsets.push(0);

        var sectionStart = 0;
        var repeats = [];
        for (var j = 0; j < measures.length; j++) {
            if (measures[j].repeatStart) sectionStart = j;
            if (measures[j].repeatEnd) {
                var count = measures[j].repeatCount || 2;
                var length = j - sectionStart + 1;
                if (count > 1 && j + 1 < measures.length) offsets[j + 1] += (count - 1) * length;
                repeats.push({ start: sectionStart + 1, end: j + 1, playCount: count });
                sectionStart = j + 1;
            }
        }

        var voltas = 0;
        var spanners = curScore.spanners || [];
        for (var v = 0; v < spanners.length; v++) {
            if (spanners[v].name === "Volta") voltas++;
        }

        var exclude = params.exclude || [];
        var reset = params.reset === true;
        return executeWithUndo(function() {
            for (var k = 0; k < measures.length; k++) {
                measures[k].noOffset = reset ? 0 : offsets[k];
                if (reset) measures[k].irregular = false;
                else if (exclude.indexOf(k + 1) !== -1) measures[k].irregular = true;
            }
            if (reset) {
                var plain = displayedNumbers();
                return { success: true, reset: true, lastMeasureNumber: plain[plain.length - 1],
                         message: "Bar numbers reset to 1-" + plain[plain.length - 1] };
            }
            var numbers = displayedNumbers();
            var changed = [];
            for (var n = 0; n < measures.length; n++) {
                if (offsets[n]) changed.push({ measure: n + 1, addToNumber: offsets[n], displayedNumber: numbers[n] });
            }
            var result = {
                success: true,
                repeats: repeats,
                offsets: changed,
                lastMeasureNumber: numbers[numbers.length - 1],
                message: "Numbered " + measures.length + " measures as played; the last one shows " + numbers[numbers.length - 1]
            };
            if (voltas) result.warning = voltas + " volta(s) in the score: 1st/2nd endings are not taken into account";
            return result;
        });
    }

    // ========================================
    // SCORE ANALYSIS
    // ========================================

    function getScore(params) {
        if (!curScore) return { error: "No score open" };

        try {
            return { success: true, analysis: getScoreSummary(params) };
        } catch (e) {
            return { error: e.toString() };
        }
    }

    // The measure's own elements: markers (Segno, Coda, To Coda, Fine), jumps (D.S. al Coda…) and
    // line, page and section breaks. They hang on the measure, not on a segment, so the annotation
    // loop never sees them. A marker's text is a symbol (<sym>coda</sym>), so the type's name is used.
    function measureElementsOf(measure) {
        var found = [];
        var els = measure.elements || [];
        for (var i = 0; i < els.length; i++) {
            var e = els[i];
            if (e.type !== Element.MARKER && e.type !== Element.JUMP && e.type !== Element.LAYOUT_BREAK) continue;
            var text = String(e.text || "").replace(/<[^>]*>/g, "");
            var name = typeof e.subtypeName === "function" ? e.subtypeName() : "";
            found.push({ name: e.name, text: e.type === Element.JUMP && text ? text : (name || text) });
        }
        return found;
    }

    // opts: startMeasure / endMeasure (1-based, inclusive), staves (list of staff indices),
    // includeElements (false returns only measure positions, which navigation uses).
    function getScoreSummary(opts) {
        if (!curScore) return { error: "No score open" };

        opts = opts || {};
        var total = curScore.nmeasures;
        var numbers = displayedNumbers();
        var first = Math.max(1, opts.startMeasure || 1);
        var last = Math.min(total, opts.endMeasure || total);
        var includeElements = opts.includeElements !== false;

        var staffIndices = [];
        if (opts.staves && opts.staves.length) {
            for (var s = 0; s < opts.staves.length; s++) {
                if (opts.staves[s] >= 0 && opts.staves[s] < curScore.nstaves) staffIndices.push(opts.staves[s]);
            }
        } else {
            for (var a = 0; a < curScore.nstaves; a++) staffIndices.push(a);
        }

        var score = {
            title: curScore.metaTag("workTitle") || curScore.title || "",
            numMeasures: total,
            startMeasure: first,
            endMeasure: last,
            measures: [],
            staves: []
        };

        var partOf = staffParts();
        for (var i = 0; i < staffIndices.length; i++) {
            var idx = staffIndices[i];
            var staff = curScore.staves && curScore.staves[idx] ||
                       (typeof curScore.staff === "function" ? curScore.staff(idx) : null);
            var part = partOf[idx];
            score.staves.push({
                name: `staff${idx}`,
                index: idx,
                partName: part ? (part.longName || part.partName || "") : "",
                shortName: part ? (part.shortName || "") : (staff ? staff.shortName : ""),
                instrumentId: part ? (part.instrumentId || "") : "",
                isDrums: part ? isDrumPart(part) : false,
                visible: staff ? !staff.invisible : true
            });
        }

        var m = getMeasure(first);
        for (var n = first; m && n <= last; n++, m = m.nextMeasure) {
            var startTick = measureStartTick(m);
            var endTick = measureEndTick(m);
            var entry = { measure: n, number: numbers[n - 1], startTick: startTick, durationTicks: endTick - startTick };
            if (m.repeatStart) entry.repeatStart = true;
            if (m.repeatEnd) entry.repeatEnd = m.repeatCount || 2;
            if (m.irregular) entry.irregular = true;  // excluded from the bar count (e.g. a count-in bar)

            if (includeElements) {
                entry.numElements = 0;
                entry.elements = {};
                for (var j = 0; j < staffIndices.length; j++) {
                    entry.elements[`staff${staffIndices[j]}`] = [];
                }

                entry.markings = [];
                var seg = m.firstSegment;
                while (seg && seg.tick < endTick) {
                    for (var k = 0; k < staffIndices.length; k++) {
                        for (var v = 0; v < 4; v++) {
                            var processed = processElement(seg.elementAt(staffIndices[k] * 4 + v));
                            if (processed) {
                                processed.startTick = seg.tick;
                                processed.voice = v;
                                entry.elements[`staff${staffIndices[k]}`].push(processed);
                                entry.numElements++;
                            }
                        }
                    }
                    var annotations = seg.annotations || [];
                    for (var a = 0; a < annotations.length; a++) {
                        var ann = annotations[a];
                        var annStaff = Math.floor(ann.track / 4);
                        if (staffIndices.indexOf(annStaff) === -1) continue;
                        entry.markings.push({
                            name: ann.name,
                            text: typeof ann.subtypeName === "function" && ann.name === "Dynamic" ? ann.subtypeName()
                                  : String(ann.text || "").replace(/<[^>]*>/g, ""),
                            staff: annStaff,
                            startTick: seg.tick,
                            highlighted: isMarkingHighlight(ann) ? true : false
                        });
                    }
                    seg = seg.next;
                }
                entry.measureElements = measureElementsOf(m);
            }
            score.measures.push(entry);
        }
        return score;
    }

    // File operations for the selected live document
    function readDocumentFileState() {
        var model = null;
        try {
            // Score itself has no path/dirty properties in 4.7.5. This native
            // read-only model reads the current project's path and needSave.
            model = Qt.createQmlObject(
                'import MuseScore.AppShell 1.0; MainWindowTitleProvider {}', root,
                "MCPDocumentFileState");
            model.load();
            return {available: true, path: model.filePath || null,
                    modified: Boolean(model.fileModified)};
        } catch (e) {
            return {available: false, path: null, modified: null};
        } finally {
            if (model) model.destroy();
        }
    }

    function getFileInfo() {
        if (!curScore) return {error: "No score open"};
        var state = readDocumentFileState();
        return {success: true, scoreId: BridgeState.observeScore(curScore),
                name: curScore.scoreName || "", title: curScore.metaTag("workTitle") || "",
                path: state.path, modified: state.modified,
                fileInfoAvailable: state.available,
                isNative: Boolean(state.path && /\.(mscz|mscx)$/i.test(state.path))};
    }

    function validateFileTarget(params) {
        if (!curScore) return {error: "No score open"};
        if (!params || !params.expectedScoreId ||
                params.expectedScoreId !== BridgeState.observeScore(curScore)) {
            return {error: "The target document changed. No file operation was performed."};
        }
        return null;
    }

    function saveCurrentScore(params) {
        var invalid = validateFileTarget(params);
        if (invalid) return invalid;
        var before = getFileInfo();
        if (!before.fileInfoAvailable || !before.isNative || !before.path) {
            return {error: "This score has no verified native file path. Save it as a native score in MuseScore first."};
        }
        if (before.path !== params.expectedPath) {
            return {error: "The document file path changed. No save was performed."};
        }
        if (before.modified) cmd("file-save");
        var after = getFileInfo();
        return {success: true, path: after.path, scoreId: after.scoreId,
                modified: after.modified, already_saved: !before.modified};
    }

    function writeScoreFile(params) {
        var invalid = validateFileTarget(params);
        if (invalid) return invalid;
        // The native MSCZ/MSCX plugin writer is not implemented in 4.7.5 and
        // opens a blocking error dialog. Native copies are made in Python from
        // a verified clean MSCZ file; never route those formats here.
        var formats = ["musicxml", "mxl", "pdf", "mid"];
        if (typeof params.path !== "string" ||
                !/^([A-Za-z]:[\\/]|\/)/.test(params.path) ||
                formats.indexOf(params.format) < 0) {
            return {error: "An absolute output path and supported format are required."};
        }
        // MuseScore writeScore exports a copy. It does not rename the current
        // document or clear unsaved changes; the MCP result states that explicitly.
        if (!writeScore(curScore, params.path, params.format)) {
            return {error: "MuseScore could not write the score file."};
        }
        return {success: true, path: params.path,
                scoreId: BridgeState.observeScore(curScore), document_path_changed: false};
    }

    // Explicit voices (1..4)
    function voiceInteger(value, minimum, maximum, name) {
        if (typeof value !== "number" || !isFinite(value) || Math.floor(value) !== value || value < minimum || value > maximum) {
            throw new Error(name + " must be an integer between " + minimum + " and " + maximum);
        }
        return value;
    }

    function voiceMeasureRange(params) {
        if (!curScore) throw new Error("No score open");
        params = params || {};
        var staff = voiceInteger(params.staff, 0, curScore.nstaves - 1, "staff");
        var first = voiceInteger(params.firstMeasure === undefined ? 1 : params.firstMeasure, 1, curScore.nmeasures, "firstMeasure");
        var last = voiceInteger(params.lastMeasure === undefined ? curScore.nmeasures : params.lastMeasure, first, curScore.nmeasures, "lastMeasure");
        var measures = [];
        var measure = curScore.firstMeasure;
        for (var index = 1; measure && index <= last; index++, measure = measure.nextMeasure) {
            if (index >= first) {
                var start = measure.tick.ticks;
                var end = start + measure.ticks.ticks;
                if (!(end > start)) throw new Error("Cannot determine actual measure duration");
                measures.push({measure: index, startTick: start, endTick: end, nativeMeasure: measure});
            }
        }
        if (measures.length !== last - first + 1) throw new Error("Measure range is unavailable");
        return {staff: staff, firstMeasure: first, lastMeasure: last, measures: measures};
    }

    function voiceElements(measure, staff, voice) {
        var result = [];
        var track = staff * 4 + voice - 1;
        for (var segment = measure.nativeMeasure.firstSegment; segment && segment.tick < measure.endTick; segment = segment.next) {
            var element = segment.elementAt(track);
            var processed = processElement(element);
            if (!processed) continue;
            processed.startTick = segment.tick;
            processed.staff = staff;
            processed.voice = voice;
            processed.track = track;
            processed.isTie = false;
            if (element.name === "Chord") {
                for (var n = 0; n < element.notes.length; n++) {
                    if (element.notes[n].tieForward || element.notes[n].tieBack) processed.isTie = true;
                }
            }
            result.push(processed);
        }
        return result;
    }

    function getVoiceContent(params) {
        try {
            var range = voiceMeasureRange(params);
            var voice = voiceInteger(params.voice, 1, 4, "voice");
            var measures = [];
            for (var i = 0; i < range.measures.length; i++) {
                var measure = range.measures[i];
                measures.push({measure: measure.measure, startTick: measure.startTick, endTick: measure.endTick,
                               elements: voiceElements(measure, range.staff, voice)});
            }
            return {success: true, staff: range.staff, voice: voice, firstMeasure: range.firstMeasure,
                    lastMeasure: range.lastMeasure, ticksPerQuarter: division, measures: measures};
        } catch (e) { return {error: e.toString()}; }
    }

    function explicitVoiceCursor(staff, voice, tick) {
        var cursor = curScore.newCursor();
        cursor.staffIdx = staff;
        cursor.voice = voice - 1;
        // rewindToTick skips empty voices. This exact API never searches ahead.
        if (typeof cursor.rewindToFraction !== "function") throw new Error("Voice editing requires MuseScore 4.6 or later");
        cursor.rewindToFraction(fraction(tick, division * 4));
        return cursor;
    }

    function findVoiceElement(measure, staff, voice, chordsOnly) {
        var track = staff * 4 + voice - 1;
        for (var segment = measure.nativeMeasure.firstSegment; segment && segment.tick < measure.endTick; segment = segment.next) {
            var element = segment.elementAt(track);
            if (element && element.name === "Chord") return element;
            if (!chordsOnly && element && element.name === "Rest" && !element.gap) return element;
        }
        return null;
    }

    function fillVoiceMeasure(measure, staff, voice) {
        var cursor = explicitVoiceCursor(staff, voice, measure.startTick);
        if (!cursor.segment || cursor.tick !== measure.startTick) throw new Error("Cannot locate measure start");
        cursor.setDuration(measure.endTick - measure.startTick, division * 4);
        cursor.addRest();
        cursor = explicitVoiceCursor(staff, voice, measure.startTick);
        if (!cursor.element || cursor.element.name !== "Rest") throw new Error("MuseScore did not create a rest");
        if (cursor.element.actualDuration.ticks !== measure.endTick - measure.startTick) {
            // Meters such as 5/8 have no single ordinary note duration. The
            // native duration setter expands/splits rests to cover the bar.
            cursor.element.duration = fraction(measure.endTick - measure.startTick, division * 4);
        }
        var elements = voiceElements(measure, staff, voice);
        var coveredUntil = measure.startTick;
        for (var i = 0; i < elements.length; i++) {
            if (elements[i].name !== "Rest" || elements[i].startTick !== coveredUntil || elements[i].durationTicks <= 0) {
                throw new Error("MuseScore could not fill this measure with rests; edit rolled back");
            }
            coveredUntil += elements[i].durationTicks;
        }
        if (coveredUntil !== measure.endTick) throw new Error("Rest duration differs from the measure length; edit rolled back");
    }

    function changeVoiceContents(params, clear) {
        var range, voice, pending = [], skipped = [];
        try {
            range = voiceMeasureRange(params);
            voice = voiceInteger(params.voice, 1, 4, "voice");
            for (var i = 0; i < range.measures.length; i++) {
                var measure = range.measures[i];
                var elements = voiceElements(measure, range.staff, voice);
                if (clear) {
                    for (var j = 0; j < elements.length; j++) {
                        if (elements[j].isTuplet || elements[j].isTie) throw new Error("Clearing tied notes or tuplets is not supported; no measures changed");
                    }
                }
                var alreadyRest = elements.length === 1 && elements[0].name === "Rest" &&
                    elements[0].startTick === measure.startTick && elements[0].durationTicks === measure.endTick - measure.startTick;
                if ((!clear && elements.length > 0) || (clear && (elements.length === 0 || (voice === 1 && alreadyRest)))) skipped.push(measure.measure);
                else pending.push(measure);
            }
        } catch (e) { return {error: e.toString()}; }
        var response = {success: true, staff: range.staff, voice: voice, firstMeasure: range.firstMeasure,
                        lastMeasure: range.lastMeasure, changedMeasures: [], skippedMeasures: skipped,
                        operation: clear ? "clear_voice" : "create_voice", fixedVoiceSlots: 4};
        if (pending.length === 0) return response;
        var untouched = voiceSnapshot(range, [voice]);
        return executeWithUndo(function() {
            for (var i = 0; i < pending.length; i++) {
                var measure = pending[i];
                if (!clear || voice === 1) fillVoiceMeasure(measure, range.staff, voice);
                else {
                    var limit = voiceElements(measure, range.staff, voice).length * 3 + 8;
                    // Deleting a chord creates a rest. Deleting rests can merge or
                    // remove neighbouring objects, so never reuse cached wrappers.
                    for (var step = 0; step < limit; step++) {
                        var element = findVoiceElement(measure, range.staff, voice, true) ||
                                      findVoiceElement(measure, range.staff, voice, false);
                        if (!element) break;
                        removeElement(element);
                    }
                    if (voiceElements(measure, range.staff, voice).length !== 0) {
                        throw new Error("MuseScore could not fully clear the voice; edit rolled back");
                    }
                }
                response.changedMeasures.push(measure.measure);
            }
            if (voiceSnapshot(range, [voice]) !== untouched) throw new Error("Another voice or staff changed; edit rolled back");
            return response;
        });
    }

    function voiceSnapshot(range, excludedVoices) {
        var snapshot = [];
        for (var i = 0; i < range.measures.length; i++) {
            for (var staff = 0; staff < curScore.nstaves; staff++) {
                for (var voice = 1; voice <= 4; voice++) {
                    if (staff === range.staff && excludedVoices.indexOf(voice) >= 0) continue;
                    snapshot.push(voiceElements(range.measures[i], staff, voice));
                }
            }
        }
        return JSON.stringify(snapshot);
    }

    function voiceDurationTicks(duration) {
        if (!duration) throw new Error("duration is required");
        var numerator = voiceInteger(duration.numerator, 1, 100000, "duration.numerator");
        var denominator = voiceInteger(duration.denominator, 1, 1024, "duration.denominator");
        if ((denominator & (denominator - 1)) !== 0) throw new Error("duration.denominator must be a power of two");
        var ticks = division * 4 * numerator / denominator;
        if (Math.floor(ticks) !== ticks || ticks <= 0 || ticks > division * 16) throw new Error("Unsupported duration");
        return ticks;
    }

    function voiceInsertionPlan(params, isRest) {
        params = params || {};
        var range = voiceMeasureRange({staff: params.staff, firstMeasure: params.measure, lastMeasure: params.measure});
        voiceInteger(params.measure, 1, curScore.nmeasures, "measure");
        var voice = voiceInteger(params.voice, 1, 4, "voice");
        var measure = range.measures[0];
        var tick = measure.startTick + voiceInteger(params.offsetTicks === undefined ? 0 : params.offsetTicks, 0, measure.endTick - measure.startTick - 1, "offsetTicks");
        var duration = voiceDurationTicks(params.duration);
        if (tick + duration > measure.endTick) throw new Error("Duration crosses the measure boundary; split the entry into separate measures");
        if (!isRest) voiceInteger(params.pitch, 0, 127, "pitch");
        if (params.tpc !== undefined) voiceInteger(params.tpc, -1, 33, "tpc");
        if (params.addToChord !== undefined && typeof params.addToChord !== "boolean") throw new Error("addToChord must be boolean");
        var elements = voiceElements(measure, range.staff, voice);
        var anchor = measure.startTick;
        var atTarget = null;
        for (var i = 0; i < elements.length; i++) {
            var element = elements[i];
            var end = element.startTick + element.durationTicks;
            if (element.startTick === tick) atTarget = element;
            if (element.startTick <= tick && end > tick) anchor = element.startTick;
            else if (end <= tick) anchor = Math.max(anchor, end);
            if (element.startTick < tick + duration && end > tick) {
                if (element.name === "MeasureRepeat") throw new Error("This measure has a measure-repeat sign; remove the sign first");
                if (element.isTuplet || element.isTie) throw new Error("Editing tied notes or tuplets is not supported by this voice tool");
                if (element.name === "Chord" && element.startTick < tick) throw new Error("Position is inside an existing note; choose its onset or replace it first");
            }
        }
        if (params.addToChord === true && (!atTarget || atTarget.name !== "Chord" || atTarget.durationTicks !== duration)) {
            throw new Error("addToChord requires an existing chord of the same duration at the exact position");
        }
        if (params.addToChord === true && atTarget.notes.some(function(note) { return note.pitchMidi === params.pitch; })) {
            throw new Error("This pitch already exists in the target chord");
        }
        // Splitting an ordinary rest creates a missing onset without changing other voices.
        if (anchor < tick && (tick - anchor) % (division / 32) !== 0) {
            throw new Error("A new onset inside a rest must be on a 1/128-note grid");
        }
        return {range: range, measure: measure, voice: voice, tick: tick, duration: duration, anchor: anchor, atTarget: atTarget};
    }

    // A cursor of the voice exactly at `tick`. Rests from `anchor` (the start of the rest or gap around it) up to
    // there establish a real onset, even when another voice sustains one long note.
    function voiceCursorAtOnset(staff, voice, anchor, tick) {
        var cursor = explicitVoiceCursor(staff, voice, anchor);
        if (!cursor.segment || cursor.tick !== anchor) throw new Error("Cannot locate the beginning of the target voice's rest or gap");
        var fillTick = anchor;
        while (fillTick < tick) {
            var gap = tick - fillTick;
            var step = division * 4;
            while (step > gap) step /= 2;
            cursor.setDuration(step, division * 4);
            cursor.addRest();
            fillTick += step;
            cursor = explicitVoiceCursor(staff, voice, fillTick);
            if (!cursor.segment || cursor.tick !== fillTick) throw new Error("Could not create the requested onset");
        }
        return cursor;
    }

    // Whether one note can show this length: a power-of-two value with at most four dots.
    function notatableTicks(ticks) {
        var units = ticks / (division / 32);
        if (units < 1 || Math.floor(units) !== units) return false;
        while (units % 2 === 0) units /= 2;
        return units <= 31 && ((units + 1) & units) === 0;
    }

    // Note values that add up to `ticks`, longest first, or shortest first when that starts better in the beat.
    function notatablePieces(offset, ticks) {
        if (notatableTicks(ticks)) return [ticks];
        var pieces = [];
        var left = ticks;
        while (left > 0) {
            var value = division * 16;
            while (value > left) value /= 2;
            if (value < division / 32) throw new Error("Duration cannot be written as note values");
            pieces.push(value);
            left -= value;
        }
        return offset % pieces[0] === 0 ? pieces : pieces.reverse();
    }

    // Spell a note by its tonal pitch class in concert pitch; a transposing staff keeps its own distance.
    function spellNote(note, tpc) {
        var transposition = note.tpc2 - note.tpc1;
        if (tpc + transposition < -1 || tpc + transposition > 33) throw new Error("This staff's transposition has no written form of that spelling; edit rolled back");
        note.tpc1 = tpc;
        note.tpc2 = tpc + transposition;
        if (note.tpc1 !== tpc || note.tpc2 !== tpc + transposition) throw new Error("MuseScore did not accept the note spelling; edit rolled back");
    }

    // Turn the chords that start in [from, to) into rests: all of them, or only those lasting beyond `to`.
    // MuseScore would otherwise strike such a chord again after the new note.
    function removeVoiceChords(measure, staff, voice, from, to, onlyLonger) {
        var removed = 0;
        var elements = voiceElements(measure, staff, voice);
        for (var i = 0; i < elements.length; i++) {
            var event = elements[i];
            if (event.name !== "Chord" || event.startTick < from || event.startTick >= to) continue;
            if (onlyLonger && event.startTick + event.durationTicks <= to) continue;
            removeElement(explicitVoiceCursor(staff, voice, event.startTick).element);
            removed++;
        }
        return removed;
    }

    function chordsOutside(range, voice, spans) {
        var music = [];
        for (var i = 0; i < range.measures.length; i++) {
            var elements = voiceElements(range.measures[i], range.staff, voice);
            for (var j = 0; j < elements.length; j++) {
                var tick = elements[j].startTick;
                var inside = spans.some(function(span) { return tick >= span.tick && tick < span.end; });
                if (elements[j].name === "Chord" && !inside) music.push(elements[j]);
            }
        }
        return JSON.stringify(music, withoutTies);
    }

    function voiceNotesPlan(params) {
        params = params || {};
        if (!Array.isArray(params.events) || !params.events.length) throw new Error("events must be a nonempty array");
        if (params.events.length > 500) throw new Error("At most 500 events in one call");
        var voice = voiceInteger(params.voice, 1, 4, "voice");
        var first = 1e9, last = 0;
        for (var i = 0; i < params.events.length; i++) {
            var number = voiceInteger(params.events[i].measure, 1, curScore.nmeasures, "events[" + i + "].measure");
            first = Math.min(first, number);
            last = Math.max(last, number);
        }
        // One more bar: the last event may be tied into it.
        var range = voiceMeasureRange({staff: params.staff, firstMeasure: first, lastMeasure: Math.min(last + 1, curScore.nmeasures)});
        var events = params.events.map(function(source, index) {
            var label = "events[" + index + "]";
            try {
                var measure = range.measures[source.measure - first];
                var tick = measure.startTick + voiceInteger(source.offsetTicks === undefined ? 0 : source.offsetTicks, 0,
                                                            measure.endTick - measure.startTick - 1, "offsetTicks");
                var duration = voiceDurationTicks(source.duration);
                if (tick + duration > measure.endTick) throw new Error("duration crosses the measure boundary; write two events and set tie on the first");
                if (!Array.isArray(source.notes)) throw new Error("notes must be an array; an empty one is a rest");
                var pitches = [];
                source.notes.forEach(function(note) {
                    voiceInteger(note.pitch, 0, 127, "pitch");
                    if (note.tpc !== undefined) voiceInteger(note.tpc, -1, 33, "tpc");
                    if (pitches.indexOf(note.pitch) >= 0) throw new Error("pitch " + note.pitch + " is given twice");
                    pitches.push(note.pitch);
                });
                if (source.tie !== undefined && typeof source.tie !== "boolean") throw new Error("tie must be boolean");
                if (source.tie && !pitches.length) throw new Error("a rest cannot be tied");
                return {index: index, measure: measure, tick: tick, end: tick + duration, notes: source.notes, tie: source.tie === true,
                        pieces: notatablePieces(tick - measure.startTick, duration)};
            } catch (e) { throw new Error(label + ": " + (e.message || e)); }
        });
        events.sort(function(a, b) { return a.tick - b.tick; });
        for (var n = 1; n < events.length; n++) {
            if (events[n].tick < events[n - 1].end) throw new Error("events[" + events[n].index + "] overlaps events[" + events[n - 1].index + "]");
        }
        events.forEach(function(event) {
            voiceElements(event.measure, range.staff, voice).forEach(function(old) {
                if (old.startTick >= event.end || old.startTick + old.durationTicks <= event.tick) return;
                if (old.name === "MeasureRepeat") throw new Error("events[" + event.index + "]: the measure has a measure-repeat sign; remove the sign first");
                if (old.isTuplet || old.isTie) throw new Error("events[" + event.index + "]: replacing tied notes or tuplets is not supported");
                if (old.name === "Chord" && old.startTick < event.tick &&
                    !events.some(function(other) { return old.startTick >= other.tick && old.startTick < other.end; })) {
                    throw new Error("events[" + event.index + "]: position is inside an existing note; shorten it with clearVoiceRange first");
                }
            });
        });
        return {range: range, voice: voice, events: events};
    }

    // Write many notes, chords and rests of one voice as one undo step.
    function writeVoiceNotes(params) {
        var plan;
        try { plan = voiceNotesPlan(params); }
        catch (e) { return {error: e.toString()}; }
        var staff = plan.range.staff, voice = plan.voice;
        var untouched = voiceSnapshot(plan.range, [voice]);
        var outside = chordsOutside(plan.range, voice, plan.events);
        return executeWithUndo(function() {
            var splits = [], ties = [], partialTies = [], chords = 0, rests = 0;
            plan.events.forEach(function(event) { removeVoiceChords(event.measure, staff, voice, event.tick, event.end, false); });
            plan.events.forEach(function(event) {
                var tick = event.tick;
                event.pieces.forEach(function(ticks, index) {
                    var anchor = event.measure.startTick;
                    voiceElements(event.measure, staff, voice).forEach(function(old) {
                        if (old.startTick <= tick && old.startTick + old.durationTicks > tick) anchor = old.startTick;
                        else if (old.startTick + old.durationTicks <= tick) anchor = Math.max(anchor, old.startTick + old.durationTicks);
                    });
                    if ((tick - anchor) % (division / 32) !== 0) throw new Error("events[" + event.index + "]: the onset must be on a 1/128-note grid");
                    var cursor = voiceCursorAtOnset(staff, voice, anchor, tick);
                    cursor.setDuration(ticks, division * 4);
                    if (!event.notes.length) cursor.addRest();
                    else {
                        cursor.addNote(event.notes[0].pitch, false);
                        for (var n = 1; n < event.notes.length; n++) {
                            var note = newElement(Element.NOTE);
                            note.pitch = event.notes[n].pitch;
                            explicitVoiceCursor(staff, voice, tick).add(note);
                        }
                        var chord = explicitVoiceCursor(staff, voice, tick).element;
                        event.notes.forEach(function(wanted) {
                            var written = chord && chord.name === "Chord" ? noteWithPitch(chord, wanted.pitch) : null;
                            if (!written) throw new Error("events[" + event.index + "]: MuseScore did not write pitch " + wanted.pitch + "; edit rolled back");
                            if (wanted.tpc !== undefined) spellNote(written, wanted.tpc);
                        });
                        if (index < event.pieces.length - 1 || event.tie) ties.push({tick: tick, event: event, inner: index < event.pieces.length - 1});
                    }
                    tick += ticks;
                });
                if (event.notes.length) chords++; else rests++;
                if (event.pieces.length > 1) splits.push({index: event.index, pieces: event.pieces});
            });
            // Only now: MuseScore treats tied chords as one, so both must be complete.
            ties.forEach(function(tie) {
                var first = explicitVoiceCursor(staff, voice, tie.tick).element;
                var second = nextVoiceElement(plan.range, voice, tie.tick + 1);
                if (!second || second.element.name !== "Chord" || second.tick > tie.tick + first.actualDuration.ticks + 1) {
                    throw new Error("events[" + tie.event.index + "]: no chord directly follows to tie to; edit rolled back");
                }
                var result = tieMatchingNotes(first, second.element, tie.tick, staff, null, voice);
                if (result.error) throw new Error("events[" + tie.event.index + "]: " + result.error.replace("at the cursor", "of this event") + "; edit rolled back");
                if (tie.inner && result.skipped.length) throw new Error("events[" + tie.event.index + "]: MuseScore did not tie every note; edit rolled back");
                if (!tie.inner && result.skipped.length) partialTies.push({index: tie.event.index, tiedPitches: result.tied, skippedPitches: result.skipped});
            });
            plan.events.forEach(function(event) {
                var written = voiceElements(event.measure, staff, voice).filter(function(element) {
                    return element.startTick >= event.tick && element.startTick < event.end;
                });
                var covered = event.tick;
                var wanted = event.notes.map(function(note) { return note.pitch; }).sort().join();
                written.forEach(function(element, index) {
                    var pitches = (element.notes || []).map(function(note) { return note.pitchMidi; }).sort().join();
                    if (element.startTick !== covered || pitches !== wanted || (event.notes.length && element.durationTicks !== event.pieces[index])) covered = -1;
                    else covered += element.durationTicks;
                });
                if (covered !== event.end) throw new Error("events[" + event.index + "]: MuseScore did not write the requested music; edit rolled back");
            });
            if (chordsOutside(plan.range, voice, plan.events) !== outside) throw new Error("MuseScore changed other notes of this voice; edit rolled back");
            if (voiceSnapshot(plan.range, [voice]) !== untouched) throw new Error("MuseScore changed another voice or staff; edit rolled back");
            if (ties.length) selectionState = {startStaff: staff, endStaff: staff + 1, startTick: plan.events[0].tick, elements: []};
            return {success: true, staff: staff, voice: voice, chordsWritten: chords, restsWritten: rests, splitEvents: splits, partialTies: partialTies,
                    message: "Wrote " + chords + " notes or chords and " + rests + " rests"};
        });
    }

    // Make part of a bar silent in one voice. Chords that start in it go entirely; a chord held into it is shortened.
    function clearVoiceRange(params) {
        var range, voice, measure, tick, end, held = null;
        try {
            params = params || {};
            voiceInteger(params.measure, 1, curScore ? curScore.nmeasures : 1, "measure");
            range = voiceMeasureRange({staff: params.staff, firstMeasure: params.measure, lastMeasure: params.measure});
            voice = voiceInteger(params.voice, 1, 4, "voice");
            measure = range.measures[0];
            tick = measure.startTick + voiceInteger(params.offsetTicks === undefined ? 0 : params.offsetTicks, 0, measure.endTick - measure.startTick - 1, "offsetTicks");
            end = tick + voiceDurationTicks(params.duration);
            if (end > measure.endTick) throw new Error("Duration crosses the measure boundary; clear each measure separately");
            voiceElements(measure, range.staff, voice).forEach(function(old) {
                if (old.startTick >= end || old.startTick + old.durationTicks <= tick) return;
                if (old.name === "MeasureRepeat") throw new Error("This measure has a measure-repeat sign; remove the sign first");
                if (old.isTuplet || old.isTie) throw new Error("Clearing tied notes or tuplets is not supported; remove the tie first");
                if (old.name === "Chord" && old.startTick < tick) {
                    if (old.startTick + old.durationTicks > end) throw new Error("The range is in the middle of a longer note; clear to the end of that note");
                    if (!notatableTicks(tick - old.startTick)) throw new Error("The note before the range would get a length that no single note can show");
                    held = old;
                }
            });
        } catch (e) { return {error: e.toString()}; }
        var untouched = voiceSnapshot(range, [voice]);
        return executeWithUndo(function() {
            if (held) explicitVoiceCursor(range.staff, voice, held.startTick).element.duration = fraction(tick - held.startTick, division * 4);
            var removed = removeVoiceChords(measure, range.staff, voice, tick, end, false);
            voiceElements(measure, range.staff, voice).forEach(function(left) {
                if (left.name === "Chord" && left.startTick < end && left.startTick + left.durationTicks > tick) throw new Error("MuseScore did not clear the range; edit rolled back");
                if (held && left.startTick === held.startTick && left.durationTicks !== tick - held.startTick) throw new Error("MuseScore did not shorten the note correctly; edit rolled back");
            });
            if (voiceSnapshot(range, [voice]) !== untouched) throw new Error("MuseScore changed another voice or staff; edit rolled back");
            return {success: true, staff: range.staff, voice: voice, measure: params.measure, startTick: tick, endTick: end,
                    removedChords: removed, shortenedChords: held ? 1 : 0, message: "Range cleared to rests"};
        });
    }

    // Change title, subtitle, composer and lyricist in the open score, without a reload. "" removes one.
    function setScoreTitle(params) {
        if (!curScore) return {error: "No score open"};
        params = params || {};
        var fields = {title: ["title", Tid.TITLE, "workTitle"], subtitle: ["subtitle", Tid.SUBTITLE, "subtitle"],
                      composer: ["composer", Tid.COMPOSER, "composer"], lyricist: ["poet", Tid.POET, "lyricist"]};
        var names = Object.keys(fields).filter(function(name) { return params[name] !== undefined; });
        if (!names.length) return {error: "Give at least one of title, subtitle, composer, lyricist"};
        for (var i = 0; i < names.length; i++) {
            if (typeof params[names[i]] !== "string") return {error: names[i] + " must be a string"};
        }
        function find(style) {
            for (var box = curScore.firstMeasure.prev; box; box = box.prev) {
                var elements = box.name === "VBox" ? box.elements || [] : [];
                for (var e = 0; e < elements.length; e++) if (elements[e].name === "Text" && elements[e].subStyle === style) return elements[e];
            }
            return null;
        }
        // Text.text is markup; the fields are plain text.
        function plain(markup) {
            return markup.replace(/<[^>]*>/g, "").replace(/&lt;/g, "<").replace(/&gt;/g, ">").replace(/&quot;/g, '"').replace(/&amp;/g, "&");
        }
        // Meta tags are not part of MuseScore's undo.
        var oldTags = {};
        names.forEach(function(name) { oldTags[name] = curScore.metaTag(fields[name][2]); });
        var result = executeWithUndo(function() {
            var previous = {};
            names.forEach(function(name) {
                var field = fields[name];
                var text = find(field[1]);
                previous[name] = text ? plain(text.text) : "";
                var markup = params[name].replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
                if (!markup) { if (text) removeElement(text); }
                else if (text) text.text = markup;
                else curScore.addText(field[0], markup);
                var now = find(field[1]);
                if (markup ? !now || !now.text : now) throw new Error("MuseScore did not change the " + name + "; edit rolled back");
                curScore.setMetaTag(field[2], params[name]);
            });
            return {success: true, changed: names, previous: previous, message: "Changed " + names.join(", ")};
        });
        if (result.error) names.forEach(function(name) { curScore.setMetaTag(fields[name][2], oldTags[name]); });
        return result;
    }

    function writeVoiceElement(params, isRest) {
        var plan;
        try {
            plan = voiceInsertionPlan(params, isRest);
            if (!notatableTicks(plan.duration)) {
                if (params.addToChord === true) throw new Error("addToChord needs a duration that one note can show");
                // No single note shows this length (5/8, say): write tied notes instead.
                var split = writeVoiceNotes({staff: params.staff, voice: params.voice, events: [{
                    measure: params.measure, offsetTicks: params.offsetTicks, duration: params.duration,
                    notes: isRest ? [] : [{pitch: params.pitch, tpc: params.tpc}]}]});
                if (split.error) return split;
                return {success: true, staff: plan.range.staff, voice: plan.voice, measure: params.measure,
                        startTick: plan.tick, durationTicks: plan.duration, splitInto: split.splitEvents[0].pieces,
                        message: isRest ? "Rest written as several rests" : "Note written as tied notes"};
            }
        } catch (e) { return {error: e.toString()}; }
        var untouched = voiceSnapshot(plan.range, [plan.voice]);
        return executeWithUndo(function() {
            if (params.addToChord !== true) removeVoiceChords(plan.measure, plan.range.staff, plan.voice, plan.tick, plan.tick + plan.duration, true);
            var cursor = voiceCursorAtOnset(plan.range.staff, plan.voice, plan.anchor, plan.tick);
            cursor.setDuration(params.duration.numerator, params.duration.denominator);
            if (isRest) cursor.addRest();
            else if (params.addToChord === true) {
                var note = newElement(Element.NOTE);
                note.pitch = params.pitch;
                cursor.add(note);
            } else cursor.addNote(params.pitch, false);
            var check = explicitVoiceCursor(plan.range.staff, plan.voice, plan.tick);
            if (!isRest && params.tpc !== undefined && check.element && check.element.name === "Chord") {
                spellNote(noteWithPitch(check.element, params.pitch), params.tpc);
            }
            var written = processElement(check.element);
            if (!written || written.name !== (isRest ? "Rest" : "Chord") || written.durationTicks !== plan.duration) {
                throw new Error("MuseScore did not write the requested voice/duration; edit rolled back");
            }
            if (!isRest && !written.notes.some(function(note) { return note.pitchMidi === params.pitch; })) {
                throw new Error("MuseScore did not write the requested pitch; edit rolled back");
            }
            if (voiceSnapshot(plan.range, [plan.voice]) !== untouched) {
                throw new Error("MuseScore changed another voice or staff; edit rolled back");
            }
            return {success: true, staff: plan.range.staff, voice: plan.voice, measure: params.measure,
                    startTick: plan.tick, durationTicks: plan.duration, element: written,
                    message: isRest ? "Rest written to explicit voice" : "Note written to explicit voice"};
        });
    }

    // The first chord or rest of a voice at or after fromTick, across barlines, or null.
    function nextVoiceElement(range, voice, fromTick) {
        var track = range.staff * 4 + voice - 1;
        for (var i = 0; i < range.measures.length; i++) {
            var measure = range.measures[i];
            if (measure.endTick <= fromTick) continue;
            for (var segment = measure.nativeMeasure.firstSegment; segment && segment.tick < measure.endTick; segment = segment.next) {
                if (segment.tick < fromTick) continue;
                var element = segment.elementAt(track);
                if (element && processElement(element)) {
                    return {element: element, tick: segment.tick, measure: measure.measure, measureStart: measure.startTick};
                }
            }
        }
        return null;
    }

    function withoutTies(key, value) {
        return key === "isTie" || key === "tieForward" || key === "tieBack" ? undefined : value;
    }

    // One voice without its tie flags: a tie must not change any pitch, onset or duration.
    function voiceMusicWithoutTies(range, voice) {
        var music = [];
        for (var i = 0; i < range.measures.length; i++) music.push(voiceElements(range.measures[i], range.staff, voice));
        return JSON.stringify(music, withoutTies);
    }

    function voiceTiePlan(params) {
        params = params || {};
        var range = voiceMeasureRange({staff: params.staff, firstMeasure: params.measure, lastMeasure: params.measure});
        voiceInteger(params.measure, 1, curScore.nmeasures, "measure");
        var voice = voiceInteger(params.voice, 1, 4, "voice");
        var start = range.measures[0];
        var tick = start.startTick + voiceInteger(params.offsetTicks === undefined ? 0 : params.offsetTicks, 0,
                                                  start.endTick - start.startTick - 1, "offsetTicks");
        var requested = null;
        if (params.pitches !== undefined && params.pitches !== null) {
            if (!Array.isArray(params.pitches) || !params.pitches.length) throw new Error("pitches must be a nonempty array; omit it to tie every common pitch");
            requested = params.pitches;
            for (var p = 0; p < requested.length; p++) voiceInteger(requested[p], 0, 127, "pitches");
        }
        // The chord can end at the barline, and the tie command could write into the bar after the second chord.
        range = voiceMeasureRange({staff: params.staff, firstMeasure: params.measure,
                                   lastMeasure: Math.min(params.measure + 2, curScore.nmeasures)});
        var first = nextVoiceElement(range, voice, tick);
        if (!first || first.tick !== tick || first.element.name !== "Chord") {
            throw new Error("No note or chord of voice " + voice + " starts at this position");
        }
        var end = tick + first.element.actualDuration.ticks;
        var second = nextVoiceElement(range, voice, tick + 1);
        // One tick of tolerance: tuplet durations can round.
        if (!second || second.tick > end + 1) throw new Error("No note or chord of voice " + voice + " directly follows this one");
        if (second.element.name !== "Chord") throw new Error("The next element of voice " + voice + " is a rest: a tie needs a note of the same pitch");

        // A note already tied to something else (or from another voice) cannot get this tie too.
        var candidates = requested || chordPitches(first.element);
        for (var c = 0; c < candidates.length; c++) {
            var from = noteWithPitch(first.element, candidates[c]);
            var to = noteWithPitch(second.element, candidates[c]);
            if (from && to && !!from.tieForward !== !!to.tieBack) {
                throw new Error("Pitch " + candidates[c] + " is already tied to a different note");
            }
        }
        return {range: range, voice: voice, first: first, second: second, requested: requested};
    }

    // Remove the ties that start at the chord at an explicit staff/voice/measure/offset. The notes stay.
    function removeVoiceTie(params) {
        var range, voice, tick, candidates, tied = [], notTied = [];
        try {
            params = params || {};
            voiceInteger(params.measure, 1, curScore ? curScore.nmeasures : 1, "measure");
            range = voiceMeasureRange({staff: params.staff, firstMeasure: params.measure, lastMeasure: Math.min(params.measure + 1, curScore.nmeasures)});
            voice = voiceInteger(params.voice, 1, 4, "voice");
            var measure = range.measures[0];
            tick = measure.startTick + voiceInteger(params.offsetTicks === undefined ? 0 : params.offsetTicks, 0, measure.endTick - measure.startTick - 1, "offsetTicks");
            var chord = explicitVoiceCursor(range.staff, voice, tick).element;
            if (!chord || chord.name !== "Chord") throw new Error("No note or chord of voice " + voice + " starts at this position");
            candidates = params.pitches || chordPitches(chord);
            if (!Array.isArray(candidates) || !candidates.length) throw new Error("pitches must be a nonempty array; omit it to remove every tie of the chord");
            candidates.forEach(function(pitch) {
                voiceInteger(pitch, 0, 127, "pitches");
                var note = noteWithPitch(chord, pitch);
                var list = note && note.tieForward ? tied : notTied;
                if (list.indexOf(pitch) < 0) list.push(pitch);
            });
            if (!tied.length) throw new Error("No tie starts at the given pitches of this chord");
        } catch (e) { return {error: e.toString()}; }
        var untouched = voiceSnapshot(range, [voice]);
        var music = voiceMusicWithoutTies(range, voice);
        return executeWithUndo(function() {
            tied.forEach(function(pitch) {
                removeElement(noteWithPitch(explicitVoiceCursor(range.staff, voice, tick).element, pitch).tieForward);
                if (noteWithPitch(explicitVoiceCursor(range.staff, voice, tick).element, pitch).tieForward) throw new Error("MuseScore did not remove the tie of pitch " + pitch);
            });
            if (voiceMusicWithoutTies(range, voice) !== music || voiceSnapshot(range, [voice]) !== untouched) throw new Error("MuseScore changed other music; edit rolled back");
            return {success: true, staff: range.staff, voice: voice, measure: params.measure, startTick: tick,
                    untiedPitches: tied, notTied: notTied, message: "Removed the tie of pitch " + tied.join(", ")};
        });
    }

    // Tie the chord at an explicit staff/voice/measure/offset to the same pitches in the next chord of that voice.
    function addVoiceTie(params) {
        var plan;
        try { plan = voiceTiePlan(params); }
        catch (e) { return {error: e.toString()}; }
        var staff = plan.range.staff, voice = plan.voice;
        var untouched = voiceSnapshot(plan.range, [voice]);
        var music = voiceMusicWithoutTies(plan.range, voice);
        return executeWithUndo(function() {
            var result = tieMatchingNotes(plan.first.element, plan.second.element, plan.first.tick, staff, plan.requested, voice);
            if (result.error) return {error: result.error.replace("at the cursor", "at this position")};
            if (result.tied.length) {
                var target = explicitVoiceCursor(staff, voice, plan.second.tick).element;
                for (var i = 0; i < result.tied.length; i++) {
                    var note = target ? noteWithPitch(target, result.tied[i]) : null;
                    if (!note || !note.tieBack) throw new Error("MuseScore did not tie pitch " + result.tied[i] + " to the next chord of this voice; edit rolled back");
                }
                if (voiceMusicWithoutTies(plan.range, voice) !== music) throw new Error("MuseScore changed notes or durations; edit rolled back");
                if (voiceSnapshot(plan.range, [voice]) !== untouched) throw new Error("MuseScore changed another voice or staff; edit rolled back");
                selectionState = {startStaff: staff, endStaff: staff + 1, startTick: plan.first.tick, elements: []};
            }
            return {success: true, staff: staff, voice: voice, measure: params.measure, startTick: plan.first.tick,
                    nextMeasure: plan.second.measure, nextOffsetTicks: plan.second.tick - plan.second.measureStart,
                    nextTick: plan.second.tick, tiedPitches: result.tied, alreadyTied: result.alreadyTied,
                    skippedPitches: result.skipped, message: tieMessage(result)};
        });
    }

    function voiceExchangeSignature(range, voice) {
        var signature = [];
        for (var i = 0; i < range.measures.length; i++) {
            var elements = voiceElements(range.measures[i], range.staff, voice);
            var silenceStart = range.measures[i].startTick;
            for (var j = 0; j < elements.length; j++) {
                var element = elements[j];
                // Normalize silence: native exchange fills missing voice-1 rests.
                if (element.name !== "Chord") continue;
                if (element.startTick > silenceStart) signature.push({restStart: silenceStart, restEnd: element.startTick});
                delete element.voice;
                delete element.track;
                signature.push(element);
                silenceStart = element.startTick + element.durationTicks;
            }
            if (silenceStart < range.measures[i].endTick) signature.push({restStart: silenceStart, restEnd: range.measures[i].endTick});
        }
        return JSON.stringify(signature);
    }

    function exchangeVoices(params) {
        var range, a, b;
        try {
            range = voiceMeasureRange(params);
            a = voiceInteger(params.voiceA, 1, 4, "voiceA");
            b = voiceInteger(params.voiceB, 1, 4, "voiceB");
            if (a === b) throw new Error("Choose two different voices");
            var excerpts = curScore.excerpts || [];
            for (var e = 0; e < excerpts.length; e++) {
                var part = excerpts[e].partScore;
                if (part && part.is(curScore)) throw new Error("Voice exchange requires the full score, not an extracted part");
            }
        } catch (e) { return {error: e.toString()}; }
        var beforeA = voiceExchangeSignature(range, a);
        var beforeB = voiceExchangeSignature(range, b);
        var untouched = voiceSnapshot(range, [a, b]);
        // Outside startCmd, selectRange resolves its actual segments immediately.
        // Inside a command it stores deferred range ticks instead.
        var start = range.measures[0].startTick;
        try {
            var end = range.measures[range.measures.length - 1].endTick;
            curScore.selection.clear();
            if (!curScore.selection.selectRange(start, end, range.staff, range.staff + 1)) {
                throw new Error("MuseScore could not select the measure range");
            }
            var selection = curScore.selection;
            var lastMeasure = curScore.lastMeasure;
            var scoreEnd = lastMeasure.tick.ticks + lastMeasure.ticks.ticks;
            if (!selection.startSegment || selection.startSegment.tick !== start ||
                (selection.endSegment && selection.endSegment.tick !== end) ||
                (!selection.endSegment && end !== scoreEnd) ||
                selection.startStaff !== range.staff || selection.endStaff !== range.staff + 1) {
                throw new Error("MuseScore widened the selection (possibly a multimeasure rest); exchange cancelled");
            }
        } catch (e) { return {error: e.toString()}; }
        return executeWithUndo(function() {
            cmd("voice-x" + Math.min(a, b) + Math.max(a, b));
            if (voiceExchangeSignature(range, a) !== beforeB || voiceExchangeSignature(range, b) !== beforeA ||
                voiceSnapshot(range, [a, b]) !== untouched) {
                throw new Error("Voice exchange was unavailable or affected an unexpected target; edit rolled back. Use the full score, not an extracted part");
            }
            selectionState = {startStaff: range.staff, endStaff: range.staff + 1, startTick: start, elements: []};
            return {success: true, staff: range.staff, voiceA: a, voiceB: b,
                    firstMeasure: range.firstMeasure, lastMeasure: range.lastMeasure, message: "Voices exchanged over complete measures"};
        });
    }

    // BEGIN PRESENT NOTATION REVISION
    // Structured, full-score notation rewrites. All voice indexes here are 0..3.
    // processCommand cases: read_notation_events -> readNotationEvents(params),
    // apply_notation_plan -> applyNotationPlan(params),
    // arrange_notation_parts -> arrangeNotationParts(params).
    function revisionMeasures() {
        var result = [];
        for (var m = curScore.firstMeasure, index = 1; m; m = m.nextMeasure, index++) {
            result.push({measure: index, startTick: m.tick.ticks,
                         endTick: m.tick.ticks + m.ticks.ticks, nativeMeasure: m});
        }
        if (!result.length || result.length !== curScore.nmeasures) throw new Error("Cannot enumerate full score measures");
        return result;
    }

    function revisionSources(sources) {
        var result = [], seen = {};
        if (sources === undefined) {
            for (var s = 0; s < curScore.nstaves; s++) for (var v = 0; v < 4; v++) result.push({staff: s, voice: v});
            return result;
        }
        if (!Array.isArray(sources) || !sources.length) throw new Error("sources must be a nonempty array");
        for (var i = 0; i < sources.length; i++) {
            var staff = voiceInteger(sources[i].staff, 0, curScore.nstaves - 1, "source.staff");
            var voice = voiceInteger(sources[i].voice, 0, 3, "source.voice");
            var key = staff * 4 + voice;
            if (seen[key]) throw new Error("Duplicate source track");
            seen[key] = true;
            result.push({staff: staff, voice: voice});
        }
        result.sort(function(a, b) { return a.staff * 4 + a.voice - b.staff * 4 - b.voice; });
        return result;
    }

    function revisionNote(note) {
        return {pitch: note.pitch, tpc1: note.tpc1, tpc2: note.tpc2,
                userVelocity: note.userVelocity, veloType: note.veloType,
                tieBack: !!note.tieBack, tieForward: !!note.tieForward,
                tieBackTick: note.tieBack && note.tieBack.startNote ? note.tieBack.startNote.parent.parent.tick : null,
                tieForwardTick: note.tieForward && note.tieForward.endNote ? note.tieForward.endNote.parent.parent.tick : null,
                tieBackTrack: note.tieBack && note.tieBack.startNote ? note.tieBack.startNote.track : null,
                tieForwardTrack: note.tieForward && note.tieForward.endNote ? note.tieForward.endNote.track : null};
    }

    function revisionTracks(sources, measures, rejectUnsupported) {
        var tracks = [];
        for (var i = 0; i < sources.length; i++) {
            var source = sources[i], track = source.staff * 4 + source.voice, events = [];
            for (var mi = 0; mi < measures.length; mi++) {
                var measure = measures[mi];
                for (var segment = measure.nativeMeasure.firstSegment; segment && segment.tick < measure.endTick; segment = segment.next) {
                    var el = segment.elementAt(track);
                    if (!el || (el.name !== "Chord" && el.name !== "Rest")) continue;
                    var unsupported = [];
                    if (el.tuplet) unsupported.push("tuplet");
                    if (el.lyrics && el.lyrics.length) unsupported.push("lyrics");
                    if (el.elements && el.elements.length) unsupported.push("chord/rest attachments");
                    if (el.staffMove) unsupported.push("cross-staff notation");
                    var notes = [];
                    if (el.name === "Chord") {
                        if (el.graceNotes && el.graceNotes.length) unsupported.push("grace notes");
                        if (el.articulations && el.articulations.length) unsupported.push("articulations");
                        if (el.arpeggio) unsupported.push("arpeggio");
                        if (el.tremoloSingleChord || el.tremoloTwoChord) unsupported.push("tremolo");
                        for (var ni = 0; ni < el.notes.length; ni++) {
                            var n = el.notes[ni];
                            if (n.elements && n.elements.length) unsupported.push("note attachments");
                            if (n.tuning && n.tuning !== 0) unsupported.push("microtonal tuning");
                            var attached = [n.spannerForward, n.spannerBack];
                            for (var a = 0; a < attached.length; a++) if (attached[a]) {
                                for (var z = 0; z < attached[a].length; z++) if (attached[a][z].name !== "Tie") unsupported.push("note spanner");
                            }
                            notes.push(revisionNote(n));
                        }
                        notes.sort(function(a, b) { return a.pitch - b.pitch; });
                    }
                    if (rejectUnsupported && unsupported.length) throw new Error("Unsupported " + unsupported.join(", ") + " at staff " + source.staff + ", measure " + measure.measure);
                    events.push({tick: segment.tick, durationTicks: el.actualDuration.ticks, notes: notes,
                                 gap: el.name === "Rest" && !!el.gap, unsupported: unsupported});
                }
            }
            tracks.push({staff: source.staff, voice: source.voice, events: events});
        }
        return tracks;
    }

    function revisionFingerprint(value) {
        var text = JSON.stringify(value), h = 2166136261;
        for (var i = 0; i < text.length; i++) {
            h ^= text.charCodeAt(i);
            h = (h + (h << 1) + (h << 4) + (h << 7) + (h << 8) + (h << 24)) >>> 0;
        }
        return "fnv1a32:" + h.toString(16) + ":" + text.length;
    }

    function revisionParts() {
        var result = [];
        for (var p = 0; p < curScore.parts.length; p++) {
            var part = curScore.parts[p];
            result.push({partIndex: p, startStaff: part.startTrack / 4, endStaff: part.endTrack / 4,
                         instrumentId: part.instrumentId, longName: part.longName, shortName: part.shortName, partName: part.partName});
        }
        return result;
    }

    function readNotationEvents(params) {
        try {
            if (!curScore) throw new Error("No score open");
            params = params || {};
            var sources = revisionSources(params.sources), measures = revisionMeasures();
            var tracks = revisionTracks(sources, measures, false);
            return {success: true, scoreId: BridgeState.observeScore(curScore), nstaves: curScore.nstaves,
                    nmeasures: curScore.nmeasures, endTick: measures[measures.length - 1].endTick,
                    ticksPerQuarter: division, sources: sources, tracks: tracks, parts: revisionParts(),
                    capabilities: {readNotationEvents: true, applyNotationPlan: true,
                                   arrangeNotationParts: typeof curScore.moveParts === "function",
                                   instrumentNames: typeof curScore.setInstrumentName === "function"},
                    measures: measures.map(function(m) { return {measure: m.measure, startTick: m.startTick, endTick: m.endTick}; }),
                    sourceFingerprint: revisionFingerprint(tracks)};
        } catch (e) { return {error: e.toString()}; }
    }

    function revisionExpected(expected, measures) {
        if (!expected || expected.scoreId !== BridgeState.observeScore(curScore)) throw new Error("Score identity changed; read and plan again");
        if (expected.nstaves !== curScore.nstaves || expected.nmeasures !== curScore.nmeasures) throw new Error("Score structure changed; read and plan again");
        if (expected.endTick !== undefined && expected.endTick !== measures[measures.length - 1].endTick) throw new Error("Score duration changed");
    }

    function revisionNativeNote(staff, voice, tick, pitch) {
        var cursor = explicitVoiceCursor(staff, voice + 1, tick);
        if (!cursor.segment || cursor.tick !== tick || !cursor.element || cursor.element.name !== "Chord") throw new Error("Expected chord is missing at " + tick);
        for (var n = 0; n < cursor.element.notes.length; n++) if (cursor.element.notes[n].pitch === pitch) return cursor.element.notes[n];
        throw new Error("Expected pitch is missing at " + tick);
    }

    function revisionValidateNote(note) {
        voiceInteger(note.pitch, 0, 127, "note.pitch");
        voiceInteger(note.tpc1, -1, 33, "note.tpc1");
        voiceInteger(note.tpc2, -1, 33, "note.tpc2");
        voiceInteger(note.userVelocity, -127, 127, "note.userVelocity");
        voiceInteger(note.veloType, 0, 1, "note.veloType");
        if (typeof note.tieForward !== "boolean") throw new Error("note.tieForward must be boolean");
    }

    function revisionPlainEvents(events) {
        return events.map(function(event) {
            var notes = event.notes.map(function(note) {
                return {pitch: note.pitch, tpc1: note.tpc1, tpc2: note.tpc2,
                        userVelocity: note.userVelocity, veloType: note.veloType, tieForward: !!note.tieForward};
            });
            notes.sort(function(a, b) { return a.pitch - b.pitch; });
            return {tick: event.tick, durationTicks: event.durationTicks, notes: notes};
        });
    }

    function revisionSoundRows(tracks, nativeInput) {
        var sounds = [];
        for (var ti = 0; ti < tracks.length; ti++) {
            var events = tracks[ti].events, active = {};
            for (var ei = 0; ei < events.length; ei++) {
                var event = events[ei], continuing = {};
                for (var ni = 0; ni < event.notes.length; ni++) {
                    var note = event.notes[ni], sounding = active[note.pitch];
                    if (sounding) {
                        if (sounding[1] !== event.tick || sounding[3] !== note.tpc1 || sounding[4] !== note.tpc2 ||
                            (nativeInput && !note.tieBack)) throw new Error("Nonadjacent or mismatched source tie chain");
                        sounding[1] = event.tick + event.durationTicks;
                    } else {
                        if (nativeInput && note.tieBack) throw new Error("Source tie begins outside its voice");
                        sounding = [event.tick, event.tick + event.durationTicks, note.pitch, note.tpc1, note.tpc2, note.userVelocity, note.veloType];
                    }
                    if (note.tieForward) continuing[note.pitch] = sounding;
                    else sounds.push({staff: tracks[ti].staff, voice: tracks[ti].voice, event: sounding});
                    delete active[note.pitch];
                }
                if (Object.keys(active).length) throw new Error("A tied source pitch has no adjacent continuation");
                active = continuing;
            }
            if (Object.keys(active).length) throw new Error("A tie extends beyond score end");
        }
        return sounds;
    }

    function revisionSoundSignature(tracks, nativeInput) {
        var rows = revisionSoundRows(tracks, nativeInput), sounds = {};
        for (var i = 0; i < rows.length; i++) sounds[JSON.stringify(rows[i].event)] = true;
        // Exact duplicate unisons may merge in the lossless arrangement mode.
        return JSON.stringify(Object.keys(sounds).sort());
    }

    function revisionReleaseSignature(rows) {
        return JSON.stringify(rows.map(function(row) {
            return JSON.stringify([row.staff, row.voice].concat(row.event));
        }).sort());
    }

    function revisionValidateReleaseEdits(sourceTracks, targets, edits, scoreEnd) {
        if (!Array.isArray(edits) || !edits.length || edits.length > 200000) throw new Error("releaseEdits must be a nonempty bounded array");
        var sourceKeys = sourceTracks.map(function(t) { return t.staff * 4 + t.voice; }).sort();
        var targetKeys = targets.map(function(t) { return t.staff * 4 + t.voice; }).sort();
        if (JSON.stringify(sourceKeys) !== JSON.stringify(targetKeys)) throw new Error("releaseEdits requires exactly the same source and target tracks");
        var rows = revisionSoundRows(sourceTracks, true), seen = {}, verified = [];
        for (var i = 0; i < edits.length; i++) {
            var edit = edits[i];
            if (!edit || Object.keys(edit).sort().join(",") !== "newEndTick,oldEndTick,pitch,staff,startTick,voice") throw new Error("Invalid releaseEdits item fields");
            voiceInteger(edit.staff, 0, curScore.nstaves - 1, "releaseEdit.staff");
            voiceInteger(edit.voice, 0, 3, "releaseEdit.voice");
            voiceInteger(edit.startTick, 0, scoreEnd - 1, "releaseEdit.startTick");
            voiceInteger(edit.pitch, 0, 127, "releaseEdit.pitch");
            voiceInteger(edit.oldEndTick, edit.startTick + 1, scoreEnd, "releaseEdit.oldEndTick");
            voiceInteger(edit.newEndTick, edit.startTick + 1, scoreEnd, "releaseEdit.newEndTick");
            if (edit.oldEndTick === edit.newEndTick) throw new Error("releaseEdit must change the end tick");
            var key = [edit.staff, edit.voice, edit.startTick, edit.pitch].join(":");
            if (seen[key]) throw new Error("Duplicate releaseEdit for a note attack");
            seen[key] = true;
            var matches = [];
            for (var ri = 0; ri < rows.length; ri++) {
                var row = rows[ri];
                if (row.staff === edit.staff && row.voice === edit.voice && row.event[0] === edit.startTick && row.event[2] === edit.pitch) matches.push(row);
            }
            if (matches.length !== 1) throw new Error("releaseEdit attack is missing or ambiguous: " + key);
            if (matches[0].event[1] !== edit.oldEndTick) throw new Error("releaseEdit oldEndTick differs from the source: " + key);
            matches[0].event[1] = edit.newEndTick;
            verified.push({staff: edit.staff, voice: edit.voice, startTick: edit.startTick, pitch: edit.pitch,
                           oldEndTick: edit.oldEndTick, newEndTick: edit.newEndTick});
        }
        var targetRows = revisionSoundRows(targets, false);
        if (revisionReleaseSignature(rows) !== revisionReleaseSignature(targetRows)) throw new Error("Timing plan changes an unauthorized release, attack, pitch, spelling, velocity or track assignment");
        return verified;
    }

    function revisionSupportedDuration(ticks) {
        for (var base = division * 16; base >= division / 256; base /= 2) {
            for (var dots = 0; dots <= 3; dots++) if (ticks === base * (2 - 1 / Math.pow(2, dots))) return true;
        }
        return false;
    }

    function applyNotationPlan(params) {
        var sources, measures, sourceTracks, targets, touched = {}, untouchedSources = [], untouched, releaseEdits = [], pedalRewrite;
        try {
            if (!curScore) throw new Error("No score open");
            measures = revisionMeasures();
            revisionExpected(params.expected, measures);
            if (params.expected.endTick === undefined) throw new Error("expected.endTick is required");
            sources = revisionSources(params.sources);
            sourceTracks = revisionTracks(sources, measures, true);
            if (revisionFingerprint(sourceTracks) !== params.expected.sourceFingerprint) throw new Error("Source notes changed; read and plan again");
            for (var s = 0; s < sources.length; s++) touched[sources[s].staff * 4 + sources[s].voice] = true;
            // Pedal and all other spanner guards run after target validation.
            if (!Array.isArray(params.targets) || !params.targets.length) throw new Error("targets must be nonempty");
            targets = params.targets;
            var destinationTracks = {};
            var scoreEnd = measures[measures.length - 1].endTick;
            for (var ti = 0; ti < targets.length; ti++) {
                var target = targets[ti];
                voiceInteger(target.staff, 0, curScore.nstaves - 1, "target.staff");
                voiceInteger(target.voice, 0, 3, "target.voice");
                var track = target.staff * 4 + target.voice;
                if (destinationTracks[track]) throw new Error("Duplicate destination track");
                destinationTracks[track] = true;
                if (!touched[track]) throw new Error("Every destination must be included in sources, including empty destination voices");
                if (!Array.isArray(target.events) || !target.events.length) throw new Error("Every target needs a full-score event timeline including rests");
                var nextTick = 0, measureIndex = 0;
                for (var ei = 0; ei < target.events.length; ei++) {
                    var event = target.events[ei];
                    voiceInteger(event.tick, 0, scoreEnd - 1, "event.tick");
                    voiceInteger(event.durationTicks, 1, scoreEnd, "event.durationTicks");
                    if (!revisionSupportedDuration(event.durationTicks)) throw new Error("Split duration into ordinary or dotted note values before applying");
                    if (event.tick !== nextTick) throw new Error("Target timeline has a gap or overlap");
                    while (measureIndex + 1 < measures.length && event.tick >= measures[measureIndex].endTick) measureIndex++;
                    if (event.tick + event.durationTicks > measures[measureIndex].endTick) throw new Error("Split events at measure boundaries");
                    if (!Array.isArray(event.notes) || event.notes.length > 128) throw new Error("Invalid event.notes");
                    var pitches = {};
                    for (var ni = 0; ni < event.notes.length; ni++) {
                        var note = event.notes[ni];
                        revisionValidateNote(note);
                        if (pitches[note.pitch]) throw new Error("Duplicate pitch in chord");
                        pitches[note.pitch] = true;
                        if (note.tieForward) {
                            var next = target.events[ei + 1], match = null;
                            if (next && next.tick === event.tick + event.durationTicks) {
                                for (var nn = 0; nn < next.notes.length; nn++) if (next.notes[nn].pitch === note.pitch) match = next.notes[nn];
                            }
                            if (!match || match.tpc1 !== note.tpc1 || match.tpc2 !== note.tpc2) throw new Error("Tie has no adjacent note of matching pitch and spelling");
                        }
                    }
                    nextTick += event.durationTicks;
                }
                if (nextTick !== scoreEnd) throw new Error("Target timeline must end at score end");
            }
            if (params.releaseEdits !== undefined) {
                releaseEdits = revisionValidateReleaseEdits(sourceTracks, targets, params.releaseEdits, scoreEnd);
            } else if (revisionSoundSignature(sourceTracks, true) !== revisionSoundSignature(targets, false)) throw new Error("Plan changes note attacks, releases, pitches, spelling or attack velocities");
            pedalRewrite = revisionPreparePedalRewrite(touched, targets, scoreEnd);
            for (var us = 0; us < curScore.nstaves; us++) for (var uv = 0; uv < 4; uv++) if (!touched[us * 4 + uv]) untouchedSources.push({staff: us, voice: uv});
            untouched = JSON.stringify(revisionTracks(untouchedSources, measures, false));
        } catch (e) { return {error: e.toString()}; }

        return executeWithUndo(function() {
            revisionDetachPedals(pedalRewrite);
            var trackKeys = Object.keys(touched);
            // First detach ties so removing one chord cannot affect another cached note wrapper.
            for (var ki = 0; ki < trackKeys.length; ki++) {
                var key = Number(trackKeys[ki]), staff = Math.floor(key / 4), voice = key % 4;
                for (var mi = 0; mi < measures.length; mi++) {
                    var measure = measures[mi];
                    var count = 0;
                    while (true) {
                        var tie = null;
                        for (var segment = measure.nativeMeasure.firstSegment; segment && segment.tick < measure.endTick && !tie; segment = segment.next) {
                            var el = segment.elementAt(key);
                            if (el && el.name === "Chord") for (var ni = 0; ni < el.notes.length; ni++) {
                                if (el.notes[ni].tieForward) { tie = el.notes[ni].tieForward; break; }
                            }
                        }
                        if (!tie) break;
                        if (++count > 4096) throw new Error("Tie removal did not converge");
                        removeElement(tie);
                    }
                }
            }
            for (var ki = 0; ki < trackKeys.length; ki++) {
                var key = Number(trackKeys[ki]), staff = Math.floor(key / 4), voice = key % 4;
                for (var mi = 0; mi < measures.length; mi++) {
                    var measure = measures[mi], count = 0;
                    while (true) {
                        var chord = findVoiceElement(measure, staff, voice + 1, true);
                        if (!chord) break;
                        if (++count > 4096) throw new Error("Chord removal did not converge");
                        removeElement(chord);
                    }
                    if (voice === 0 || destinationTracks[key]) fillVoiceMeasure(measure, staff, voice + 1);
                    else {
                        count = 0;
                        while (true) {
                            var rest = findVoiceElement(measure, staff, voice + 1, false);
                            if (!rest) break;
                            if (++count > 4096) throw new Error("Rest removal did not converge");
                            removeElement(rest);
                        }
                    }
                }
            }
            for (var ti = 0; ti < targets.length; ti++) {
                var target = targets[ti];
                for (var ei = 0; ei < target.events.length; ei++) {
                    var event = target.events[ei];
                    var cursor = explicitVoiceCursor(target.staff, target.voice + 1, event.tick);
                    if (!cursor.segment || cursor.tick !== event.tick) throw new Error("Target onset is unavailable at " + event.tick);
                    cursor.setDuration(event.durationTicks, division * 4);
                    if (!event.notes.length) cursor.addRest();
                    else {
                        cursor.addNote(event.notes[0].pitch, false);
                        cursor = explicitVoiceCursor(target.staff, target.voice + 1, event.tick);
                        for (var ni = 1; ni < event.notes.length; ni++) {
                            var newNote = newElement(Element.NOTE);
                            newNote.pitch = event.notes[ni].pitch;
                            cursor.add(newNote);
                        }
                        for (var ni = 0; ni < event.notes.length; ni++) {
                            var desired = event.notes[ni];
                            var written = revisionNativeNote(target.staff, target.voice, event.tick, desired.pitch);
                            written.tpc1 = desired.tpc1;
                            written.tpc2 = desired.tpc2;
                            written.veloType = desired.veloType;
                            written.userVelocity = desired.userVelocity;
                        }
                    }
                    var check = explicitVoiceCursor(target.staff, target.voice + 1, event.tick);
                    if (!check.element || check.element.actualDuration.ticks !== event.durationTicks) throw new Error("Unsupported duration at " + event.tick + "; rewrite rolled back");
                }
            }
            for (var ti = 0; ti < targets.length; ti++) {
                var target = targets[ti];
                for (var ei = 0; ei < target.events.length; ei++) {
                    var event = target.events[ei];
                    for (var ni = 0; ni < event.notes.length; ni++) if (event.notes[ni].tieForward) {
                        var note = revisionNativeNote(target.staff, target.voice, event.tick, event.notes[ni].pitch);
                        var nextNote = revisionNativeNote(target.staff, target.voice, event.tick + event.durationTicks, event.notes[ni].pitch);
                        if (!note.tieForward) {
                            curScore.selection.clear();
                            curScore.selection.select(note, false);
                            cmd("tie");
                        }
                        note = revisionNativeNote(target.staff, target.voice, event.tick, event.notes[ni].pitch);
                        if (!note.tieForward || !note.tieForward.endNote || !note.tieForward.endNote.is(nextNote)) throw new Error("Tie creation failed at " + event.tick);
                    }
                }
            }
            for (var ti = 0; ti < targets.length; ti++) {
                var target = targets[ti];
                var actual = revisionTracks([{staff: target.staff, voice: target.voice}], measures, true)[0];
                if (JSON.stringify(revisionPlainEvents(actual.events)) !== JSON.stringify(revisionPlainEvents(target.events))) throw new Error("Written pitches, durations, spelling, dynamics or ties differ from plan");
            }
            for (var si = 0; si < sources.length; si++) {
                var source = sources[si];
                if (destinationTracks[source.staff * 4 + source.voice]) continue;
                var cleared = revisionTracks([source], measures, false)[0];
                for (var ei = 0; ei < cleared.events.length; ei++) if (cleared.events[ei].notes.length) throw new Error("A source still contains notes");
                if (source.voice !== 0 && cleared.events.length) throw new Error("A cleared secondary voice still contains rests");
            }
            if (JSON.stringify(revisionTracks(untouchedSources, measures, false)) !== untouched) throw new Error("An unrelated voice changed; rewrite rolled back");
            revisionExpected(params.expected, revisionMeasures());
            var pedalReceipt = revisionRestorePedals(pedalRewrite, scoreEnd);
            curScore.selection.clear();
            selectionState = {startStaff: targets[0].staff, endStaff: targets[0].staff + 1, startTick: 0, elements: []};
            return {success: true, sources: sources, targets: targets.map(function(t) { return {staff: t.staff, voice: t.voice, eventCount: t.events.length}; }),
                    releaseEdits: releaseEdits, pedalPreservation: pedalReceipt,
                    message: "Native notation plan applied and verified as one undo command"};
        });
    }

    function arrangeNotationParts(params) {
        var parts = [], order, names;
        try {
            if (!curScore) throw new Error("No score open");
            revisionExpected(params.expected, revisionMeasures());
            for (var i = 0; i < curScore.parts.length; i++) parts.push(curScore.parts[i]);
            order = params.order === undefined ? parts.map(function(p, index) { return index; }) : params.order;
            names = params.names || [];
            if (!Array.isArray(order) || order.length !== parts.length) throw new Error("order must be a permutation of all part indexes");
            var seen = {};
            for (var i = 0; i < order.length; i++) {
                voiceInteger(order[i], 0, parts.length - 1, "part index");
                if (seen[order[i]]) throw new Error("Duplicate part index");
                seen[order[i]] = true;
            }
            if (!Array.isArray(names)) throw new Error("names must be an array");
            for (var i = 0; i < names.length; i++) {
                voiceInteger(names[i].partIndex, 0, parts.length - 1, "name.partIndex");
                if (typeof names[i].longName !== "string" || typeof names[i].shortName !== "string") throw new Error("Part longName and shortName are required strings");
            }
            if (typeof curScore.moveParts !== "function" || typeof curScore.setInstrumentName !== "function") throw new Error("Part arrangement requires MuseScore 4.7");
        } catch (e) { return {error: e.toString()}; }
        return executeWithUndo(function() {
            for (var i = 0; i < names.length; i++) {
                var name = names[i], part = parts[name.partIndex];
                curScore.setInstrumentName(part, fraction(0, 1), name.longName);
                curScore.setInstrumentAbbreviature(part, fraction(0, 1), name.shortName);
                if (part.longName !== name.longName || part.shortName !== name.shortName) throw new Error("Part name update failed");
            }
            for (var i = order.length - 2; i >= 0; i--) curScore.moveParts([parts[order[i]]], parts[order[i + 1]], 0);
            for (var i = 0; i < order.length; i++) if (!curScore.parts[i].is(parts[order[i]])) throw new Error("Part ordering failed");
            return {success: true, parts: revisionParts()};
        });
    }

    // processCommand: case "finish_notation_layout": return finishNotationLayout(command.params);
    // Uses the revision helpers from voice_revision_functions.qmlfrag.
    function layoutInitialKey(staff) {
        var found = null;
        for (var segment = curScore.firstMeasure.firstSegment; segment && segment.tick === 0; segment = segment.next) {
            var element = segment.elementAt(staff * 4);
            if (element && element.name === "KeySig") {
                if (found) throw new Error("Multiple initial key signatures on staff " + staff);
                found = element;
            }
        }
        return found;
    }

    function layoutInitialKeyState() {
        var result = [];
        for (var staff = 0; staff < curScore.nstaves; staff++) {
            var key = layoutInitialKey(staff);
            result.push({staff: staff, present: !!key, actualKey: key ? key.actualKey : null,
                         concertKey: key ? key.concertKey : null,
                         staffKey: curScore.staves[staff].key(fraction(0, 1))});
        }
        return result;
    }

    function layoutFindTitle(expectedText) {
        var matches = [];
        // .prev includes frames; .prevMeasure deliberately skips them.
        for (var frame = curScore.firstMeasure.prev; frame; frame = frame.prev) {
            if (frame.type !== Element.VBOX) continue;
            for (var i = 0; i < frame.elements.length; i++) {
                var element = frame.elements[i];
                if (element.name === "Text" && element.subStyle === Tid.TITLE && element.text === expectedText) matches.push(element);
            }
        }
        if (matches.length !== 1) throw new Error("Expected exactly one matching title in the opening vertical frame; found " + matches.length);
        return matches[0];
    }

    function finishNotationLayout(params) {
        var measures, sources, notesBefore, keysBefore, initialKeys, wanted = {}, titleElement = null;
        try {
            if (!curScore) throw new Error("No score open");
            params = params || {};
            measures = revisionMeasures();
            revisionExpected(params.expected, measures);
            initialKeys = params.initialKeys || [];
            if (!Array.isArray(initialKeys)) throw new Error("initialKeys must be an array");
            if (!initialKeys.length && params.title === undefined) throw new Error("Provide initialKeys or title");
            keysBefore = layoutInitialKeyState();
            for (var i = 0; i < initialKeys.length; i++) {
                var requested = initialKeys[i];
                voiceInteger(requested.staff, 0, curScore.nstaves - 1, "initialKeys.staff");
                voiceInteger(requested.key, -7, 7, "initialKeys.key");
                if (requested.expectedKey !== undefined) voiceInteger(requested.expectedKey, -7, 7, "initialKeys.expectedKey");
                if (wanted[requested.staff] !== undefined) throw new Error("Duplicate initialKeys.staff");
                wanted[requested.staff] = requested.key;
                var current = keysBefore[requested.staff];
                if (requested.expectedKey !== undefined &&
                    ((current.present && (current.actualKey !== requested.expectedKey || current.concertKey !== requested.expectedKey)) ||
                     (!current.present && current.staffKey !== requested.expectedKey))) {
                    throw new Error("Initial key no longer matches expectedKey on staff " + requested.staff);
                }
                if (current.present && (current.actualKey !== requested.key || current.concertKey !== requested.key)) {
                    if (requested.expectedKey === undefined) throw new Error("Existing initial key differs on staff " + requested.staff + "; provide the observed expectedKey to change it");
                }
            }
            if (params.title !== undefined) {
                if (!params.title || typeof params.title.expectedText !== "string" || typeof params.title.newText !== "string" ||
                    !params.title.expectedText.length || !params.title.newText.length) throw new Error("title requires nonempty expectedText and newText strings");
                titleElement = layoutFindTitle(params.title.expectedText);
            }
            sources = revisionSources();
            var tracksBefore = revisionTracks(sources, measures, false);
            notesBefore = JSON.stringify(tracksBefore);
            if (params.expected.sourceFingerprint !== undefined && params.expected.sourceFingerprint !== revisionFingerprint(tracksBefore)) {
                throw new Error("Score note events changed; read and plan again");
            }
        } catch (e) { return {error: e.toString()}; }
        return executeWithUndo(function() {
            for (var i = 0; i < initialKeys.length; i++) {
                var requested = initialKeys[i];
                var previous = keysBefore[requested.staff];
                if (previous.present && previous.actualKey === requested.key && previous.concertKey === requested.key) continue;
                if (previous.present) {
                    // Generated C-major headers reject property writes. Replacing the
                    // verified key also refreshes the native staff key map via add/remove.
                    removeElement(layoutInitialKey(requested.staff));
                    if (layoutInitialKey(requested.staff)) throw new Error("Could not replace the existing initial key on staff " + requested.staff);
                }
                var cursor = explicitVoiceCursor(requested.staff, 1, 0);
                if (!cursor.segment || cursor.tick !== 0) throw new Error("Cannot locate initial segment of staff " + requested.staff);
                var key = newElement(Element.KEYSIG);
                // Current plugin API calls these concertKey and actualKey; .key is not writable API.
                key.concertKey = requested.key;
                key.actualKey = requested.key;
                cursor.add(key);
            }
            if (titleElement) titleElement.text = params.title.newText;
            var after = layoutInitialKeyState();
            for (var staff = 0; staff < after.length; staff++) {
                if (wanted[staff] === undefined) {
                    if (JSON.stringify(after[staff]) !== JSON.stringify(keysBefore[staff])) throw new Error("An unrelated staff's initial key changed; completion rolled back");
                } else if (!after[staff].present || after[staff].actualKey !== wanted[staff] ||
                           after[staff].concertKey !== wanted[staff] || after[staff].staffKey !== wanted[staff]) {
                    throw new Error("Initial key signature did not take effect on staff " + staff);
                }
            }
            if (titleElement && titleElement.text !== params.title.newText) throw new Error("Title update failed");
            if (JSON.stringify(revisionTracks(sources, measures, false)) !== notesBefore) throw new Error("Note events changed; completion rolled back");
            revisionExpected(params.expected, revisionMeasures());
            return {success: true, initialKeys: after, title: titleElement ? titleElement.text : null,
                    message: "Initial key signatures and visible title updated in one undo command; all note events preserved"};
        });
    }

    // Local draft only: native sustain-pedal insertion. Route apply_pedal_plan
    // to applyPedalPlan(params). Requires the existing notation revision helpers.
    // Verified API source: MuseScore v4.7.5 src/engraving/api/v1/{elements.h,
    // scoreelement.cpp,cursor.cpp,qmlpluginapi.h}; src/engraving/dom/spanner.cpp.
    // API v1 exposes Spanner.SEGMENT, not Anchor.SEGMENT. spannerTicks is the
    // duration Fraction, despite an old header comment describing an end tick.

    function pedalObjectKeys(value, required, label) {
        if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error(label + " must be an object");
        var keys = Object.keys(value).sort(), expected = required.slice().sort();
        if (JSON.stringify(keys) !== JSON.stringify(expected)) throw new Error(label + " has missing or unknown fields");
    }

    function pedalPartForStaff(staff, parts) {
        var found = -1;
        for (var p = 0; p < parts.length; p++) {
            if (staff >= parts[p].startStaff && staff < parts[p].endStaff) {
                if (found !== -1) throw new Error("Overlapping native part staff ranges");
                found = p;
            }
        }
        if (found < 0) throw new Error("Cannot determine the native part for staff " + staff);
        return found;
    }

    function pedalSpansConflict(a, b) {
        // A lift and a fresh depression at the same tick is intentional.
        return a.partIndex === b.partIndex && a.startTick < b.endTick && b.startTick < a.endTick;
    }

    function pedalValidateSpans(spans, nstaves, scoreEnd, parts, existing) {
        if (!Array.isArray(spans) || !spans.length || spans.length > 8192) throw new Error("spans must contain 1 through 8192 intervals");
        var result = [];
        for (var i = 0; i < spans.length; i++) {
            var input = spans[i];
            pedalObjectKeys(input, input.visible === undefined ? ["staff", "startTick", "endTick"] : ["staff", "startTick", "endTick", "visible"], "span");
            if (input.visible !== undefined && typeof input.visible !== "boolean") throw new Error("span.visible must be a boolean");
            var staff = voiceInteger(input.staff, 0, nstaves - 1, "span.staff");
            var start = voiceInteger(input.startTick, 0, scoreEnd - 1, "span.startTick");
            var end = voiceInteger(input.endTick, 1, scoreEnd, "span.endTick");
            if (end <= start) throw new Error("span.endTick must be after startTick");
            var span = {staff: staff, startTick: start, endTick: end, visible: input.visible !== false, partIndex: pedalPartForStaff(staff, parts)};
            for (var j = 0; j < result.length; j++) if (pedalSpansConflict(span, result[j])) throw new Error("Requested pedal intervals overlap on the same instrument part");
            for (var j = 0; j < existing.length; j++) if (pedalSpansConflict(span, existing[j])) throw new Error("A requested interval conflicts with an existing Pedal/LetRing on the same instrument part");
            result.push(span);
        }
        result.sort(function(a, b) { return a.staff - b.staff || a.startTick - b.startTick || a.endTick - b.endTick; });
        return result;
    }

    function pedalFractionTicks(value, label) {
        if (!value || typeof value.ticks !== "number" || !isFinite(value.ticks) || Math.floor(value.ticks) !== value.ticks) throw new Error("Native " + label + " is not a tick Fraction");
        return value.ticks;
    }

    function pedalNativeSpanners(parts) {
        if (curScore.spanners === undefined || typeof curScore.spanners.length !== "number") throw new Error("Native pedal editing requires MuseScore 4.7+ score.spanners");
        var all = [], pedals = [];
        for (var i = 0; i < curScore.spanners.length; i++) {
            var nativeSpan = curScore.spanners[i];
            var start = pedalFractionTicks(nativeSpan.spannerTick, "spannerTick");
            var duration = pedalFractionTicks(nativeSpan.spannerTicks, "spannerTicks");
            var metadata = {name: nativeSpan.name, track: nativeSpan.track, track2: nativeSpan.spannerTrack2,
                            anchor: nativeSpan.anchor, startTick: start, endTick: start + duration,
                            play: nativeSpan.play, visible: nativeSpan.visible};
            if (nativeSpan.name === "Pedal" || nativeSpan.name === "LetRing") {
                var staff = Math.floor(nativeSpan.track / 4);
                voiceInteger(staff, 0, curScore.nstaves - 1, "existing Pedal staff");
                if (duration <= 0) throw new Error("Existing Pedal has an invalid duration");
                metadata.staff = staff;
                metadata.partIndex = pedalPartForStaff(staff, parts);
                metadata.beginText = nativeSpan.beginText;
                metadata.endText = nativeSpan.endText;
                metadata.beginHookType = nativeSpan.beginHookType;
                metadata.endHookType = nativeSpan.endHookType;
                metadata.lineVisible = nativeSpan.lineVisible;
                pedals.push(metadata);
            }
            all.push(metadata);
        }
        return {all: all, pedals: pedals};
    }

    function pedalMetadataSignature(spans) {
        // A multiset comparison preserves duplicate existing spanners as well.
        var serialized = spans.map(function(span) { return JSON.stringify(span); });
        serialized.sort();
        return JSON.stringify(serialized);
    }

    function pedalNativeCursor(staff, tick) {
        for (var voice = 0; voice < 4; voice++) {
            var cursor = explicitVoiceCursor(staff, voice + 1, tick);
            if (cursor.segment && cursor.tick === tick && cursor.element &&
                (cursor.element.name === "Chord" || (cursor.element.name === "Rest" && !cursor.element.gap))) return cursor;
        }
        throw new Error("Pedal start must match an existing chord/rest on staff " + staff + " at tick " + tick);
    }

    function pedalDiagnosticValue(value) {
        if (value === undefined) return "<undefined>";
        if (value === null) return null;
        if (typeof value === "string" || typeof value === "boolean" || typeof value === "number") return value;
        return String(value);
    }

    function pedalPropertyDiagnostics(actual, expected, phase) {
        var checks = {}, failures = [];
        for (var property in expected) {
            var value = actual[property], matches = value === expected[property];
            checks[property] = {actual: pedalDiagnosticValue(value), expected: expected[property], actualType: typeof value, matches: matches};
            if (!matches) failures.push(property);
        }
        return {phase: phase, checks: checks, failedProperties: failures};
    }

    function pedalThrowDiagnostics(message, diagnostics) {
        var error = new Error(message + ": " + JSON.stringify(diagnostics));
        error.pedalDiagnostics = diagnostics;
        throw error;
    }

    function pedalConfigureNative(pedal, span, track) {
        if (!pedal || pedal.name !== "Pedal" || pedal.spannerTick === undefined || pedal.spannerTicks === undefined ||
            pedal.anchor === undefined || pedal.beginHookType === undefined || pedal.endHookType === undefined ||
            pedal.lineVisible === undefined) throw new Error("The native Pedal API is incomplete");
        if (typeof Spanner === "undefined" || Spanner.SEGMENT === undefined ||
            typeof HookType === "undefined" || HookType.NONE === undefined || HookType.HOOK_90 === undefined) throw new Error("Required native pedal enums are unavailable");
        pedal.anchor = Spanner.SEGMENT;
        pedal.spannerTick = fraction(span.startTick, division * 4);
        pedal.spannerTicks = fraction(span.endTick - span.startTick, division * 4);
        // Cursor.add sets score, track, and parent. Do not depend on TRACK's
        // QVariant/SIZE_T setter or attachment-derived track2 before insertion.
        pedal.play = true;
        pedal.visible = span.visible !== false;
        pedal.lineVisible = span.visible !== false;
        pedal.beginHookType = HookType.NONE;
        pedal.endHookType = HookType.HOOK_90;
        pedal.beginText = "<sym>keyboardPedalPed</sym>";
        pedal.endText = "";
        var actual = {anchor: pedal.anchor,
                      startTick: pedal.spannerTick ? pedal.spannerTick.ticks : undefined,
                      durationTicks: pedal.spannerTicks ? pedal.spannerTicks.ticks : undefined,
                      play: pedal.play, visible: pedal.visible, lineVisible: pedal.lineVisible,
                      beginHookType: pedal.beginHookType, endHookType: pedal.endHookType,
                      beginText: pedal.beginText, endText: pedal.endText};
        var expected = {anchor: Spanner.SEGMENT, startTick: span.startTick, durationTicks: span.endTick - span.startTick,
                        play: true, visible: span.visible !== false, lineVisible: span.visible !== false, beginHookType: HookType.NONE,
                        endHookType: HookType.HOOK_90, beginText: "<sym>keyboardPedalPed</sym>", endText: ""};
        var diagnostics = pedalPropertyDiagnostics(actual, expected, "beforeInsertion");
        diagnostics.deferredAttachment = {track: {actual: pedalDiagnosticValue(pedal.track), expectedAfterInsertion: track},
                                          track2: {actual: pedalDiagnosticValue(pedal.spannerTrack2), expectedAfterInsertion: track}};
        if (diagnostics.failedProperties.length) pedalThrowDiagnostics("Native Pedal configurable properties did not accept requested values", diagnostics);
        return diagnostics;
    }

    function applyPedalPlan(params) {
        var measures, sources, parts, spans, before, noteSnapshot, sourceFingerprint, prepared = [];
        try {
            if (!curScore) throw new Error("No score open");
            pedalObjectKeys(params, ["expected", "spans"], "plan");
            pedalObjectKeys(params.expected, ["scoreId", "nstaves", "nmeasures"], "expected");
            measures = revisionMeasures();
            revisionExpected(params.expected, measures);
            parts = revisionParts();
            before = pedalNativeSpanners(parts);
            spans = pedalValidateSpans(params.spans, curScore.nstaves, measures[measures.length - 1].endTick, parts, before.pedals);
            if (typeof Element === "undefined" || Element.PEDAL === undefined) throw new Error("Native Pedal element type is unavailable");
            for (var i = 0; i < spans.length; i++) {
                var cursor = pedalNativeCursor(spans[i].staff, spans[i].startTick);
                // The native implementation can synthesize TimeTickAnchor for
                // other end ticks, but the draft deliberately requires a real
                // endpoint until that additional path has a native smoke test.
                if (spans[i].endTick !== measures[measures.length - 1].endTick) pedalNativeCursor(spans[i].staff, spans[i].endTick);
                var track = spans[i].staff * 4 + cursor.voice;
                var pedal = newElement(Element.PEDAL);
                var diagnostics = pedalConfigureNative(pedal, spans[i], track);
                prepared.push({span: spans[i], track: track, pedal: pedal, diagnostics: diagnostics});
            }
            sources = revisionSources();
            noteSnapshot = JSON.stringify(revisionTracks(sources, measures, false));
            sourceFingerprint = revisionFingerprint(JSON.parse(noteSnapshot));
        } catch (e) { return {error: e.toString(), diagnostics: e.pedalDiagnostics || null}; }

        return executeWithUndo(function() {
            for (var i = 0; i < prepared.length; i++) {
                var item = prepared[i], cursor = pedalNativeCursor(item.span.staff, item.span.startTick);
                if (cursor.voice + item.span.staff * 4 !== item.track) throw new Error("Native pedal anchor track changed");
                cursor.add(item.pedal);
            }
            if (JSON.stringify(revisionTracks(sources, revisionMeasures(), false)) !== noteSnapshot) throw new Error("Pedal insertion unexpectedly changed notes, ties, spelling, velocity, or rests");
            var after = pedalNativeSpanners(parts), expectedAll = before.all.slice(), added = [];
            for (var i = 0; i < prepared.length; i++) {
                var item = prepared[i];
                var candidates = after.pedals.filter(function(span) {
                    return span.staff === item.span.staff && span.startTick === item.span.startTick && span.endTick === item.span.endTick;
                });
                if (candidates.length !== 1) throw new Error("Native Pedal did not appear exactly once at the requested interval");
                var actual = candidates[0];
                var expected = {track: item.track, track2: item.track, anchor: Spanner.SEGMENT,
                                startTick: item.span.startTick, endTick: item.span.endTick,
                                play: true, visible: item.span.visible !== false, lineVisible: item.span.visible !== false, beginHookType: HookType.NONE,
                                endHookType: HookType.HOOK_90, beginText: "<sym>keyboardPedalPed</sym>", endText: ""};
                var diagnostics = pedalPropertyDiagnostics(actual, expected, "afterInsertion");
                if (diagnostics.failedProperties.length) pedalThrowDiagnostics("Native Pedal changed properties on insertion", diagnostics);
                expectedAll.push(actual);
                added.push(actual);
            }
            if (pedalMetadataSignature(expectedAll) !== pedalMetadataSignature(after.all)) throw new Error("An existing native spanner changed while adding pedal lines");
            return {success: true, addedPedals: spans.length, sourceFingerprint: sourceFingerprint,
                    notesUnchanged: true, spans: added,
                    preInsertDiagnostics: prepared.map(function(item) { return item.diagnostics; })};
        });
    }

    // V6 local draft: preserve segment-anchored Pedal during notation rewrite.
    // The native engine caches Chord anchors even for SEGMENT spanners. Detach
    // affected pedals before deleting chords and recreate them in the SAME undo.
    // Only exposed property values are compared; saved-score QA is still required.
    function revisionPedalValue(value, property) {
        if (value === undefined) return undefined;
        if (value === null) throw new Error("Native Pedal property is null: " + property);
        if (typeof value === "string" || typeof value === "boolean") return value;
        if (typeof value === "number" && isFinite(value)) return value;
        if (typeof value.x === "number" && typeof value.y === "number" && isFinite(value.x) && isFinite(value.y)) {
            return {x: value.x, y: value.y};
        }
        if (property === "color") return String(value);
        if (property === "beginTextAlign" || property === "continueTextAlign" || property === "endTextAlign") {
            throw new Error("Affected Pedal/LetRing rewrite cannot preserve opaque native Align property " + property +
                            "; keep this sustain track unchanged (actual type " + typeof value + ", " + String(value) + ")");
        }
        throw new Error("Cannot snapshot native Pedal property: " + property);
    }

    function revisionPedalProperties(pedal) {
        // Values exposed by the stable API v1. Skip optional unavailable values;
        // property equality is checked again on the fresh native object pre-edit.
        var names = ["play", "visible", "lineVisible", "beginHookType", "endHookType",
                     "beginText", "continueText", "endText", "lineWidth", "lineStyle",
                     "dashLineLen", "dashGapLen", "placement", "autoplace", "color",
                     "offset", "systemFlag", "textSizeSpatiumDependent",
                     "beginHookHeight", "endHookHeight", "beginTextAlign", "continueTextAlign", "endTextAlign",
                     "beginTextPosition", "continueTextPosition", "endTextPosition",
                     "beginTextPlace", "continueTextPlace", "endTextPlace",
                     "beginTextOffset", "continueTextOffset", "endTextOffset",
                     "beginFontFace", "continueFontFace", "endFontFace",
                     "beginFontSize", "continueFontSize", "endFontSize",
                     "beginFontStyle", "continueFontStyle", "endFontStyle", "gapBetweenTextAndLine",
                     "beginLineArrowHeight", "beginLineArrowWidth", "endLineArrowHeight", "endLineArrowWidth",
                     "beginFilledArrowHeight", "beginFilledArrowWidth", "endFilledArrowHeight", "endFilledArrowWidth"];
        var result = {};
        for (var i = 0; i < names.length; i++) {
            var value = revisionPedalValue(pedal[names[i]], names[i]);
            if (value !== undefined) result[names[i]] = value;
        }
        return result;
    }

    function revisionPedalTouches(nativeSpan, touched) {
        if (touched[nativeSpan.track] || touched[nativeSpan.spannerTrack2]) return true;
        var start = nativeSpan.startElement, end = nativeSpan.endElement;
        return !!((start && touched[start.track]) || (end && touched[end.track]));
    }

    function revisionNonTieSpanners(parts, detailedTracks) {
        var basic = pedalNativeSpanners(parts).all, result = [];
        for (var i = 0; i < basic.length; i++) {
            if (basic[i].name === "Tie") continue;
            var metadata = basic[i];
            if ((metadata.name === "Pedal" || metadata.name === "LetRing") &&
                (!detailedTracks || revisionPedalTouches(curScore.spanners[i], detailedTracks))) {
                metadata.properties = revisionPedalProperties(curScore.spanners[i]);
            }
            result.push(metadata);
        }
        return result;
    }

    function revisionExactPedalCursor(track, tick) {
        var cursor = explicitVoiceCursor(Math.floor(track / 4), track % 4 + 1, tick);
        if (!cursor.segment || cursor.tick !== tick || !cursor.element ||
            (cursor.element.name !== "Chord" && (cursor.element.name !== "Rest" || cursor.element.gap))) {
            throw new Error("Rewritten Pedal requires a chord/rest on original track " + track + " at tick " + tick);
        }
        return cursor;
    }

    function revisionPedalTargetAnchor(metadata, targets, touched, scoreEnd) {
        var track = metadata.track;
        if (!touched[track]) {
            revisionExactPedalCursor(track, metadata.startTick);
            if (metadata.endTick !== scoreEnd) revisionExactPedalCursor(track, metadata.endTick);
            return;
        }
        var target = null;
        for (var i = 0; i < targets.length; i++) if (targets[i].staff * 4 + targets[i].voice === track) target = targets[i];
        if (!target) throw new Error("Pedal anchor track cannot be cleared; include original track as a target");
        var start = false, end = metadata.endTick === scoreEnd;
        for (var i = 0; i < target.events.length; i++) {
            if (target.events[i].tick === metadata.startTick) start = true;
            if (target.events[i].tick === metadata.endTick) end = true;
        }
        if (!start || !end) throw new Error("Target timeline omits an existing Pedal anchor tick");
    }

    function revisionPreparedPedal(metadata) {
        var pedal = newElement(metadata.name === "LetRing" ? Element.LET_RING : Element.PEDAL);
        if (metadata.name === "LetRing") letRingConfigureNative(pedal, metadata, metadata.track);
        else pedalConfigureNative(pedal, metadata, metadata.track);
        var properties = metadata.properties;
        for (var property in properties) {
            var current = revisionPedalValue(pedal[property], property), desired = properties[property];
            if (JSON.stringify(current) === JSON.stringify(desired)) continue;
            pedal[property] = desired && typeof desired === "object" ? Qt.point(desired.x, desired.y) : desired;
        }
        if (JSON.stringify(revisionPedalProperties(pedal)) !== JSON.stringify(properties)) {
            throw new Error("Native Pedal cannot reproduce its existing properties before rewrite");
        }
        if (pedal.anchor !== metadata.anchor || pedal.spannerTick.ticks !== metadata.startTick ||
            pedal.spannerTicks.ticks !== metadata.endTick - metadata.startTick) throw new Error("Native Pedal interval preparation failed");
        return pedal;
    }

    function revisionPreparePedalRewrite(touched, targets, scoreEnd) {
        var parts = revisionParts(), before = revisionNonTieSpanners(parts, touched), prepared = [];
        for (var i = 0; i < curScore.spanners.length; i++) {
            var nativeSpan = curScore.spanners[i], start = nativeSpan.startElement, end = nativeSpan.endElement;
            var affectsStart = start && touched[start.track], affectsEnd = end && touched[end.track];
            var affectsTrack = touched[nativeSpan.track] || touched[nativeSpan.spannerTrack2];
            if (nativeSpan.name === "Tie") {
                if (!!affectsStart !== !!affectsEnd) throw new Error("A tie leaves the source track set");
                continue;
            }
            if (nativeSpan.name !== "Pedal" && nativeSpan.name !== "LetRing") {
                if ((affectsStart || affectsEnd) &&
                    ((start && (start.name === "Note" || start.name === "Chord")) ||
                     (end && (end.name === "Note" || end.name === "Chord")))) {
                    throw new Error("Affected notes carry an unsupported " + nativeSpan.name + " spanner");
                }
                continue;
            }
            if (!affectsTrack && !affectsStart && !affectsEnd) continue;
            if (typeof Spanner === "undefined" || nativeSpan.anchor !== Spanner.SEGMENT || nativeSpan.track !== nativeSpan.spannerTrack2) {
                    throw new Error("Only same-track SEGMENT Pedal/LetRing can survive notation rewrite");
            }
            voiceInteger(nativeSpan.track, 0, curScore.nstaves * 4 - 1, "Pedal.track");
            var metadata = null;
            for (var j = 0; j < before.length; j++) {
                var item = before[j];
                if (item.name === nativeSpan.name && item.track === nativeSpan.track &&
                    item.startTick === nativeSpan.spannerTick.ticks && item.endTick === nativeSpan.spannerTick.ticks + nativeSpan.spannerTicks.ticks) {
                    if (metadata) throw new Error("Ambiguous duplicate Pedal interval");
                    metadata = item;
                }
            }
            if (!metadata) throw new Error("Cannot snapshot affected Pedal");
            revisionPedalTargetAnchor(metadata, targets, touched, scoreEnd);
            prepared.push({nativeSpan: nativeSpan, pedal: revisionPreparedPedal(metadata), metadata: metadata});
        }
        return {parts: parts, before: before, prepared: prepared, touched: touched};
    }

    function revisionDetachPedals(state) {
        for (var i = 0; i < state.prepared.length; i++) removeElement(state.prepared[i].nativeSpan);
        // Catch unexpected cascading spanner changes before touching any notes.
        var expected = state.before.slice();
        for (var i = 0; i < state.prepared.length; i++) {
            var key = JSON.stringify(state.prepared[i].metadata), found = -1;
            for (var j = 0; j < expected.length; j++) if (JSON.stringify(expected[j]) === key) {found = j; break;}
            if (found < 0) throw new Error("Pedal snapshot removal accounting failed");
            expected.splice(found, 1);
        }
        if (pedalMetadataSignature(expected) !== pedalMetadataSignature(revisionNonTieSpanners(state.parts, state.touched))) {
            throw new Error("Detaching Pedal unexpectedly changed another spanner");
        }
    }

    function revisionRestorePedals(state, scoreEnd) {
        for (var i = 0; i < state.prepared.length; i++) {
            var item = state.prepared[i], metadata = item.metadata;
            var cursor = revisionExactPedalCursor(metadata.track, metadata.startTick);
            if (metadata.endTick !== scoreEnd) revisionExactPedalCursor(metadata.track, metadata.endTick);
            cursor.add(item.pedal);
        }
        var after = revisionNonTieSpanners(state.parts, state.touched);
        if (pedalMetadataSignature(state.before) !== pedalMetadataSignature(after)) {
            throw new Error("Existing non-Tie spanner metadata changed during rewrite: " + JSON.stringify({before: state.before, after: after}));
        }
        return {recreatedPedals: state.prepared.filter(function(item) { return item.metadata.name === "Pedal"; }).length,
                recreatedLetRings: state.prepared.filter(function(item) { return item.metadata.name === "LetRing"; }).length,
                nonTieSpannersUnchanged: true};
    }

    // Native LetRing insertion. Shares interval/part collision and readback
    // helpers with Pedal. A displayed staff label alone does not create this.
    function letRingConfigureNative(element, span, track) {
        if (!element || element.name !== "LetRing" || element.spannerTick === undefined || element.spannerTicks === undefined ||
            element.anchor === undefined || element.beginHookType === undefined || element.endHookType === undefined ||
            element.lineVisible === undefined) throw new Error("The native LetRing API is incomplete");
        if (typeof Spanner === "undefined" || Spanner.SEGMENT === undefined ||
            typeof HookType === "undefined" || HookType.NONE === undefined || HookType.HOOK_90 === undefined) throw new Error("Required native LetRing enums are unavailable");
        element.anchor = Spanner.SEGMENT;
        element.spannerTick = fraction(span.startTick, division * 4);
        element.spannerTicks = fraction(span.endTick - span.startTick, division * 4);
        element.play = true;
        element.visible = span.visible !== false;
        element.lineVisible = span.visible !== false;
        element.beginHookType = HookType.NONE;
        element.endHookType = HookType.HOOK_90;
        element.beginText = "let ring";
        element.endText = "";
        var actual = {anchor: element.anchor,
                      startTick: element.spannerTick ? element.spannerTick.ticks : undefined,
                      durationTicks: element.spannerTicks ? element.spannerTicks.ticks : undefined,
                      play: element.play, visible: element.visible, lineVisible: element.lineVisible,
                      beginHookType: element.beginHookType, endHookType: element.endHookType,
                      beginText: element.beginText, endText: element.endText};
        var expected = {anchor: Spanner.SEGMENT, startTick: span.startTick, durationTicks: span.endTick - span.startTick,
                        play: true, visible: span.visible !== false, lineVisible: span.visible !== false, beginHookType: HookType.NONE,
                        endHookType: HookType.HOOK_90, beginText: "let ring", endText: ""};
        var diagnostics = pedalPropertyDiagnostics(actual, expected, "beforeInsertion");
        diagnostics.deferredAttachment = {track: {actual: pedalDiagnosticValue(element.track), expectedAfterInsertion: track},
                                          track2: {actual: pedalDiagnosticValue(element.spannerTrack2), expectedAfterInsertion: track}};
        if (diagnostics.failedProperties.length) pedalThrowDiagnostics("Native LetRing configurable properties did not accept requested values", diagnostics);
        return diagnostics;
    }

    function applyLetRingPlan(params) {
        var measures, sources, parts, spans, before, noteSnapshot, sourceFingerprint, prepared = [];
        try {
            if (!curScore) throw new Error("No score open");
            pedalObjectKeys(params, ["expected", "spans"], "plan");
            pedalObjectKeys(params.expected, ["scoreId", "nstaves", "nmeasures"], "expected");
            measures = revisionMeasures();
            revisionExpected(params.expected, measures);
            parts = revisionParts();
            before = pedalNativeSpanners(parts);
            spans = pedalValidateSpans(params.spans, curScore.nstaves, measures[measures.length - 1].endTick, parts, before.pedals);
            if (typeof Element === "undefined" || Element.LET_RING === undefined) throw new Error("Native LetRing element type is unavailable");
            for (var i = 0; i < spans.length; i++) {
                var cursor = pedalNativeCursor(spans[i].staff, spans[i].startTick);
                if (spans[i].endTick !== measures[measures.length - 1].endTick) pedalNativeCursor(spans[i].staff, spans[i].endTick);
                var track = spans[i].staff * 4 + cursor.voice;
                var element = newElement(Element.LET_RING);
                var diagnostics = letRingConfigureNative(element, spans[i], track);
                prepared.push({span: spans[i], track: track, element: element, diagnostics: diagnostics});
            }
            sources = revisionSources();
            noteSnapshot = JSON.stringify(revisionTracks(sources, measures, false));
            sourceFingerprint = revisionFingerprint(JSON.parse(noteSnapshot));
        } catch (e) { return {error: e.toString(), diagnostics: e.pedalDiagnostics || null}; }

        return executeWithUndo(function() {
            for (var i = 0; i < prepared.length; i++) {
                var item = prepared[i], cursor = pedalNativeCursor(item.span.staff, item.span.startTick);
                if (cursor.voice + item.span.staff * 4 !== item.track) throw new Error("Native LetRing anchor track changed");
                cursor.add(item.element);
            }
            if (JSON.stringify(revisionTracks(sources, revisionMeasures(), false)) !== noteSnapshot) throw new Error("LetRing insertion unexpectedly changed notes, ties, spelling, velocity, or rests");
            var after = pedalNativeSpanners(parts), expectedAll = before.all.slice(), added = [];
            for (var i = 0; i < prepared.length; i++) {
                var item = prepared[i];
                var candidates = after.pedals.filter(function(span) {
                    return span.name === "LetRing" && span.staff === item.span.staff && span.startTick === item.span.startTick && span.endTick === item.span.endTick;
                });
                if (candidates.length !== 1) throw new Error("Native LetRing did not appear exactly once at the requested interval");
                var actual = candidates[0];
                var expected = {track: item.track, track2: item.track, anchor: Spanner.SEGMENT,
                                startTick: item.span.startTick, endTick: item.span.endTick,
                                play: true, visible: item.span.visible !== false, lineVisible: item.span.visible !== false, beginHookType: HookType.NONE,
                                endHookType: HookType.HOOK_90, beginText: "let ring", endText: ""};
                var diagnostics = pedalPropertyDiagnostics(actual, expected, "afterInsertion");
                if (diagnostics.failedProperties.length) pedalThrowDiagnostics("Native LetRing changed properties on insertion", diagnostics);
                expectedAll.push(actual);
                added.push(actual);
            }
            if (pedalMetadataSignature(expectedAll) !== pedalMetadataSignature(after.all)) throw new Error("An existing native spanner changed while adding LetRing lines");
            return {success: true, addedLetRings: spans.length, sourceFingerprint: sourceFingerprint,
                    notesUnchanged: true, spans: added,
                    preInsertDiagnostics: prepared.map(function(item) { return item.diagnostics; })};
        });
    }

    // Local draft; route apply_staff_text_plan to applyStaffTextPlan(params).
    // Requires notation-revision helpers, explicitVoiceCursor, voiceInteger,
    // executeWithUndo. No dependency on the pedal extension.
    // Official MuseScore v4.7.5: engraving/api/v1/{elements.h,cursor.cpp,
    // qmlpluginapi.cpp}; engraving/dom/{stafftext.h,textbase.cpp}.
    // Staff text is a segment annotation. Its text property is xmlText;
    // plain labels deliberately reject markup characters. Cursor.add sets
    // score/track/parent; do not write attachment-derived TRACK beforehand.

    function staffTextObject(value, required, label) {
        if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error(label + " must be an object");
        var keys = Object.keys(value).sort(), expected = required.slice().sort();
        if (JSON.stringify(keys) !== JSON.stringify(expected)) throw new Error(label + " has missing or unknown fields");
    }

    function staffTextPlainLabel(value) {
        if (typeof value !== "string" || !value.length || value.length > 256 ||
            value.trim() !== value || !value.trim().length || /[\u0000-\u001f\u007f<>&]/.test(value)) {
            throw new Error("Staff text must be trimmed nonblank plain text, at most 256 characters, without markup or controls");
        }
        return value;
    }

    function staffTextKey(item) {
        return JSON.stringify([item.staff, item.startTick, item.text]);
    }

    function staffTextValidateItems(items, nstaves, scoreEnd, annotations) {
        if (!Array.isArray(items) || !items.length || items.length > 1024) throw new Error("texts must contain 1 through 1024 labels");
        var result = [], seen = {}, existing = {};
        for (var i = 0; i < annotations.length; i++) {
            if (annotations[i].name === "StaffText") existing[staffTextKey(annotations[i])] = true;
        }
        for (var i = 0; i < items.length; i++) {
            var item = items[i];
            staffTextObject(item, ["staff", "startTick", "text"], "text item");
            var staff = voiceInteger(item.staff, 0, nstaves - 1, "text.staff");
            var tick = voiceInteger(item.startTick, 0, scoreEnd - 1, "text.startTick");
            var value = staffTextPlainLabel(item.text), normalized = {staff: staff, startTick: tick, text: value};
            var key = staffTextKey(normalized);
            if (seen[key]) throw new Error("Plan repeats the same staff text at one staff/tick");
            if (existing[key]) throw new Error("Existing duplicate staff text conflicts at staff " + staff + ", tick " + tick);
            seen[key] = true;
            result.push(normalized);
        }
        result.sort(function(a, b) { return a.staff - b.staff || a.startTick - b.startTick || (a.text < b.text ? -1 : a.text > b.text ? 1 : 0); });
        return result;
    }

    function staffTextSnapshotSignature(items) {
        // Preserve multiplicity, including already duplicated annotations.
        var serialized = items.map(function(item) { return JSON.stringify(item); });
        serialized.sort();
        return JSON.stringify(serialized);
    }

    function staffTextAnnotationSnapshot(measures) {
        var result = [];
        for (var mi = 0; mi < measures.length; mi++) {
            var measure = measures[mi];
            for (var segment = measure.nativeMeasure.firstSegment; segment && segment.tick < measure.endTick; segment = segment.next) {
                if (!segment.annotations || typeof segment.annotations.length !== "number") throw new Error("Native segment annotations API is unavailable");
                for (var ai = 0; ai < segment.annotations.length; ai++) {
                    var annotation = segment.annotations[ai];
                    var track = annotation.track;
                    if (typeof track !== "number" || Math.floor(track) !== track || track < 0 || track >= curScore.nstaves * 4) throw new Error("Cannot read an annotation's native track");
                    var metadata = {name: annotation.name, staff: Math.floor(track / 4), track: track,
                                    startTick: segment.tick, text: annotation.text, visible: annotation.visible};
                    if (annotation.name === "StaffText") {
                        if (typeof annotation.text !== "string" || !annotation.parent || annotation.parent.name !== "Segment" ||
                            annotation.parent.tick !== segment.tick) throw new Error("Cannot verify a StaffText's native text/parent segment");
                        metadata.parentTick = annotation.parent.tick;
                    }
                    result.push(metadata);
                }
            }
        }
        return result;
    }

    function staffTextSpannerSnapshot() {
        if (curScore.spanners === undefined || typeof curScore.spanners.length !== "number") throw new Error("Staff text preservation checks require MuseScore 4.7+ score.spanners");
        var result = [];
        for (var i = 0; i < curScore.spanners.length; i++) {
            var span = curScore.spanners[i];
            if (!span.spannerTick || !span.spannerTicks || typeof span.spannerTick.ticks !== "number" || typeof span.spannerTicks.ticks !== "number") throw new Error("Cannot read native spanner tick fractions");
            result.push({name: span.name, track: span.track, track2: span.spannerTrack2, anchor: span.anchor,
                         startTick: span.spannerTick.ticks, durationTicks: span.spannerTicks.ticks,
                         play: span.play, visible: span.visible, beginText: span.beginText,
                         continueText: span.continueText, endText: span.endText,
                         beginHookType: span.beginHookType, endHookType: span.endHookType, lineVisible: span.lineVisible});
        }
        return staffTextSnapshotSignature(result);
    }

    function staffTextNativeCursor(staff, tick) {
        for (var voice = 0; voice < 4; voice++) {
            var cursor = explicitVoiceCursor(staff, voice + 1, tick);
            if (cursor.segment && cursor.tick === tick && cursor.element &&
                (cursor.element.name === "Chord" || (cursor.element.name === "Rest" && !cursor.element.gap))) return cursor;
        }
        throw new Error("Staff text must start on an existing chord/rest at staff " + staff + ", tick " + tick);
    }

    function applyStaffTextPlan(params) {
        var measures, sources, texts, annotationsBefore, spannersBefore, notesBefore, prepared = [];
        try {
            if (!curScore) throw new Error("No score open");
            staffTextObject(params, ["expected", "texts"], "plan");
            staffTextObject(params.expected, ["scoreId", "nstaves", "nmeasures"], "expected");
            measures = revisionMeasures();
            revisionExpected(params.expected, measures);
            annotationsBefore = staffTextAnnotationSnapshot(measures);
            texts = staffTextValidateItems(params.texts, curScore.nstaves, measures[measures.length - 1].endTick, annotationsBefore);
            spannersBefore = staffTextSpannerSnapshot();
            if (typeof Element === "undefined" || Element.STAFF_TEXT === undefined) throw new Error("Native STAFF_TEXT element type is unavailable");
            for (var i = 0; i < texts.length; i++) {
                var cursor = staffTextNativeCursor(texts[i].staff, texts[i].startTick);
                var nativeText = newElement(Element.STAFF_TEXT);
                if (!nativeText || nativeText.name !== "StaffText" || nativeText.text === undefined || nativeText.visible === undefined) throw new Error("Native StaffText API is incomplete");
                nativeText.text = texts[i].text;
                nativeText.visible = true;
                if (nativeText.text !== texts[i].text || nativeText.visible !== true) throw new Error("Native StaffText did not accept the text/visibility");
                prepared.push({item: texts[i], track: texts[i].staff * 4 + cursor.voice, element: nativeText});
            }
            sources = revisionSources();
            notesBefore = JSON.stringify(revisionTracks(sources, measures, false));
        } catch (e) { return {error: e.toString()}; }

        return executeWithUndo(function() {
            for (var i = 0; i < prepared.length; i++) {
                var entry = prepared[i], cursor = staffTextNativeCursor(entry.item.staff, entry.item.startTick);
                if (cursor.voice + entry.item.staff * 4 !== entry.track) throw new Error("Native staff text anchor voice changed");
                cursor.add(entry.element);
            }
            var actualMeasures = revisionMeasures();
            if (JSON.stringify(revisionTracks(sources, actualMeasures, false)) !== notesBefore) throw new Error("Staff text insertion changed notes, ties, spelling, velocities, or rests; rolled back");
            if (staffTextSpannerSnapshot() !== spannersBefore) throw new Error("Staff text insertion changed existing spanners; rolled back");
            var annotationsAfter = staffTextAnnotationSnapshot(actualMeasures), expectedAnnotations = annotationsBefore.slice(), added = [];
            for (var i = 0; i < prepared.length; i++) {
                var entry = prepared[i];
                var candidates = annotationsAfter.filter(function(annotation) {
                    return annotation.name === "StaffText" && annotation.staff === entry.item.staff &&
                           annotation.startTick === entry.item.startTick && annotation.text === entry.item.text;
                });
                if (candidates.length !== 1) throw new Error("Native staff text was not inserted exactly once at the requested staff/tick");
                var actual = candidates[0];
                if (actual.track !== entry.track || actual.parentTick !== entry.item.startTick || actual.visible !== true) throw new Error("Native staff text track/parent tick/visibility did not match the requested anchor");
                expectedAnnotations.push(actual);
                added.push(actual);
            }
            if (staffTextSnapshotSignature(annotationsAfter) !== staffTextSnapshotSignature(expectedAnnotations)) throw new Error("An existing annotation changed while inserting staff text; rolled back");
            return {success: true, addedTexts: added.length, texts: added, notesUnchanged: true,
                    spannersUnchanged: true, annotationsUnchanged: true};
        });
    }

    // Native tablature inspection, MuseScore 4.7 API. No mutation.
    function tabStaffState(staffIndex) {
        var staff = curScore.staves[staffIndex], part = staff.part;
        var instrument = part.instrumentAtTick(fraction(0, 1));
        var data = instrument.stringData, raw = [], open = [];
        if (data) for (var i = 0; i < data.strings.length; i++) {
            raw.push(data.strings[i].pitch); open.push(data.strings[i].open);
        }
        var transpose = staff.transpose(fraction(0, 1));
        var chromatic = transpose.chromatic, diatonic = transpose.diatonic;
        var channels = [];
        for (var ci = 0; ci < instrument.channels.length; ci++) {
            var ch = instrument.channels[ci];
            channels.push({name: ch.name, midiProgram: ch.midiProgram, midiBank: ch.midiBank,
                           volume: ch.volume, pan: ch.pan, chorus: ch.chorus, reverb: ch.reverb});
        }
        return {staff: staffIndex, partStartStaff: part.startTrack / 4, partEndStaff: part.endTrack / 4,
            instrumentId: instrument.instrumentId, musicXmlId: instrument.musicXmlId,
            longName: part.longName, shortName: part.shortName, partName: part.partName,
            instrumentCount: part.instruments.length,
            isTab: staff.isTabStaff(fraction(0, 1)), isPitched: staff.isPitchedStaff(fraction(0, 1)),
            lines: staff.lines(fraction(0, 1)), clefType: staff.clefType(fraction(0, 1)),
            transposeChromatic: chromatic, transposeDiatonic: diatonic,
            rawTuning: raw, openStrings: open, effectiveTuning: raw.map(function(p) { return p + chromatic; }),
            frets: data ? data.frets : 0, capo: staff.capo(fraction(0, 1)), channels: channels};
    }

    function tabNoteState(staves, measures) {
        var rows = [];
        for (var si = 0; si < staves.length; si++) {
            var staff = staves[si];
            for (var mi = 0; mi < measures.length; mi++) {
                var m = measures[mi];
                for (var segment = m.nativeMeasure.firstSegment; segment && segment.tick < m.endTick; segment = segment.next) {
                    for (var voice = 0; voice < 4; voice++) {
                        var chord = segment.elementAt(staff * 4 + voice);
                        if (!chord || chord.name !== "Chord") continue;
                        for (var ni = 0; ni < chord.notes.length; ni++) {
                            var n = chord.notes[ni], row = revisionNote(n);
                            row.staff = staff; row.voice = voice; row.tick = segment.tick;
                            row.durationTicks = chord.actualDuration.ticks;
                            row.string = n.string; row.fret = n.fret;
                            rows.push(row);
                        }
                    }
                }
            }
        }
        rows.sort(function(a,b) {return a.staff-b.staff || a.voice-b.voice || a.tick-b.tick || a.pitch-b.pitch;});
        return rows;
    }

    function readTablatureState(params) {
        try {
            if (!curScore) throw new Error("No score open");
            params = params || {};
            var staves = params.staves, seen = {};
            if (staves === undefined) { staves = []; for (var i=0;i<curScore.nstaves;i++) staves.push(i); }
            if (!Array.isArray(staves) || !staves.length) throw new Error("staves must be a nonempty array");
            for (var j=0;j<staves.length;j++) {
                voiceInteger(staves[j],0,curScore.nstaves-1,"staff");
                if (seen[staves[j]]) throw new Error("Duplicate staff");
                seen[staves[j]]=true;
            }
            var measures=revisionMeasures(), tracks=revisionTracks(revisionSources(),measures,false);
            var state=staves.map(function(s){return tabStaffState(s);});
            var notes=tabNoteState(staves,measures);
            return {success:true,scoreId:BridgeState.observeScore(curScore),nstaves:curScore.nstaves,
                    nmeasures:curScore.nmeasures,endTick:measures[measures.length-1].endTick,
                    sourceFingerprint:revisionFingerprint(tracks),staves:state,notes:notes,
                    tablatureFingerprint:revisionFingerprint({staves:state,notes:notes}),
                    capabilities:{setStaffType:typeof curScore.setStaffType === "function",replaceInstrument:typeof curScore.replaceInstrument === "function"}};
        } catch(e) { return {error:e.toString()}; }
    }

    // Explicit whole-staff TAB engraving transaction. Never edits note pitch/time.
    function tabNoteKey(n) { return [n.staff,n.voice,n.tick,n.pitch].join(":"); }

    // Bounded native attack relocation: destination must be one exact existing
    // chord/rest of the full attack duration. Does not rewrite whole tracks.
    function applyAttackRelocationPlan(params) {
        var measures, sources, before, rows, expectedRows, spans, annotations, prepared = [], seen = {};
        try {
            measures = revisionMeasures();
            revisionExpected(params.expected, measures);
            sources = revisionSources();
            before = revisionTracks(sources, measures, false);
            if (revisionFingerprint(before) !== params.expected.sourceFingerprint) throw new Error("Score changed since relocation plan");
            rows = revisionSoundRows(before, true);
            expectedRows = JSON.parse(JSON.stringify(rows));
            spans = pedalMetadataSignature(pedalNativeSpanners(revisionParts()).all.filter(function(s) { return s.name !== "Tie"; }));
            annotations = staffTextSnapshotSignature(staffTextAnnotationSnapshot(measures));
            if (!Array.isArray(params.moves) || !params.moves.length || params.moves.length > 32) throw new Error("Use 1 to 32 bounded attack moves");
            for (var i = 0; i < params.moves.length; i++) {
                var m = params.moves[i];
                voiceInteger(m.fromStaff, 0, curScore.nstaves - 1, "fromStaff");
                voiceInteger(m.toStaff, 0, curScore.nstaves - 1, "toStaff");
                voiceInteger(m.voice, 0, 3, "voice");
                voiceInteger(m.startTick, 0, measures[measures.length - 1].endTick - 1, "startTick");
                voiceInteger(m.endTick, m.startTick + 1, measures[measures.length - 1].endTick, "endTick");
                voiceInteger(m.pitch, 0, 127, "pitch");
                if (m.fromStaff === m.toStaff) throw new Error("Source and destination must differ");
                var key = [m.fromStaff,m.voice,m.startTick,m.pitch].join(":");
                if (seen[key]) throw new Error("Duplicate moved attack");
                seen[key] = true;
                var match = expectedRows.filter(function(r) { return r.staff === m.fromStaff && r.voice === m.voice && r.event[0] === m.startTick && r.event[1] === m.endTick && r.event[2] === m.pitch; });
                if (match.length !== 1) throw new Error("Missing or ambiguous moved attack");
                var sourceTrack = before.filter(function(t) { return t.staff === m.fromStaff && t.voice === m.voice; })[0];
                var chain = sourceTrack.events.filter(function(e) { return e.tick >= m.startTick && e.tick < m.endTick && e.notes.some(function(n) { return n.pitch === m.pitch; }); });
                if (!chain.length || chain[0].tick !== m.startTick || chain[chain.length-1].tick + chain[chain.length-1].durationTicks !== m.endTick) throw new Error("Incomplete source tie chain");
                for (var j = 0; j < chain.length; j++) {
                    if (chain[j].unsupported.length) throw new Error("Source has unsupported attachment");
                    var sn = chain[j].notes.filter(function(n) { return n.pitch === m.pitch; })[0];
                    if (sn.tieBack !== (j > 0) || sn.tieForward !== (j + 1 < chain.length)) throw new Error("Tie leaves moved attack");
                    var nativeNote = revisionNativeNote(m.fromStaff,m.voice,chain[j].tick,m.pitch);
                    var ch = nativeNote.parent;
                    for (var k=0;k<curScore.spanners.length;k++) {
                        var sp=curScore.spanners[k];
                        if (sp.name === "Tie") continue;
                        if ((sp.startElement && (sp.startElement.is(nativeNote) || sp.startElement.is(ch))) ||
                            (sp.endElement && (sp.endElement.is(nativeNote) || sp.endElement.is(ch)))) throw new Error("Moved note/chord anchors another spanner");
                    }
                }
                var target = explicitVoiceCursor(m.toStaff,m.voice+1,m.startTick);
                if (!target.segment || target.tick !== m.startTick || !target.element ||
                    (target.element.name !== "Chord" && target.element.name !== "Rest") || target.element.actualDuration.ticks !== m.endTick-m.startTick || target.element.tuplet) throw new Error("Destination must be one exact chord/rest matching attack duration");
                if (target.element.name === "Chord") for(var n=0;n<target.element.notes.length;n++) if(target.element.notes[n].pitch===m.pitch) throw new Error("Destination already has pitch");
                if(target.element.name === "Rest") for(var k=0;k<curScore.spanners.length;k++) {
                    var sp=curScore.spanners[k];
                    if(sp.name!=="Tie" && ((sp.startElement && sp.startElement.is(target.element)) || (sp.endElement && sp.endElement.is(target.element)))) throw new Error("Destination rest anchors spanner");
                }
                prepared.push({move:m, chain:chain, data:chain[0].notes.filter(function(n){return n.pitch===m.pitch;})[0]});
                match[0].staff=m.toStaff;
            }
        } catch(e) {return {error:e.toString()};}
        return executeWithUndo(function() {
            for(var i=0;i<prepared.length;i++) {
                var p=prepared[i], m=p.move;
                // Remove ties first, then reacquire wrappers after each mutation.
                for(var j=0;j<p.chain.length;j++) {
                    var n=revisionNativeNote(m.fromStaff,m.voice,p.chain[j].tick,m.pitch);
                    if(n.tieForward) removeElement(n.tieForward);
                }
                for(var j=p.chain.length-1;j>=0;j--) {
                    var e=p.chain[j], n=revisionNativeNote(m.fromStaff,m.voice,e.tick,m.pitch), ch=n.parent;
                    if(ch.notes.length>1) removeElement(n);
                    else {
                        removeElement(ch);
                        var c=explicitVoiceCursor(m.fromStaff,m.voice+1,e.tick);
                        if(!c.segment || c.tick!==e.tick) throw new Error("Removed source anchor lost");
                        c.setDuration(e.durationTicks,division*4); c.addRest();
                    }
                }
                var c=explicitVoiceCursor(m.toStaff,m.voice+1,m.startTick);
                if(c.element.name==="Rest") {c.setDuration(m.endTick-m.startTick,division*4); c.addNote(m.pitch,false);}
                else {var nn=newElement(Element.NOTE);nn.pitch=m.pitch;c.add(nn);}
                var nn=revisionNativeNote(m.toStaff,m.voice,m.startTick,m.pitch);
                nn.tpc1=p.data.tpc1;nn.tpc2=p.data.tpc2;nn.veloType=p.data.veloType;nn.userVelocity=p.data.userVelocity;
            }
            var after=revisionTracks(sources,revisionMeasures(),false);
            if(revisionReleaseSignature(revisionSoundRows(after,true))!==revisionReleaseSignature(expectedRows)) throw new Error("Relocation changed an unauthorized sounding event");
            if(spans!==pedalMetadataSignature(pedalNativeSpanners(revisionParts()).all.filter(function(s){return s.name!=="Tie";}))) throw new Error("Relocation changed an unrelated spanner");
            if(annotations!==staffTextSnapshotSignature(staffTextAnnotationSnapshot(revisionMeasures()))) throw new Error("Relocation changed annotations");
            revisionExpected(params.expected,revisionMeasures());
            return {success:true,moves:params.moves,sourceFingerprint:revisionFingerprint(after),attacksPreserved:true,spannersPreserved:true,annotationsPreserved:true};
        });
    }

    function applyTablaturePlan(params) {
        var measures,sources,beforeTracks,beforeStates=[],beforeSpanners,beforeTexts;
        var beforeNotes,requested={},noteMap={},prepared=[],replacementParts={};
        try {
            if (!curScore) throw new Error("No score open");
            if (typeof curScore.setStaffType !== "function") throw new Error("MuseScore 4.7 setStaffType API required");
            pedalObjectKeys(params,["expected","staves","notes"],"plan");
            measures=revisionMeasures(); revisionExpected(params.expected,measures);
            sources=revisionSources(); beforeTracks=revisionTracks(sources,measures,false);
            if (params.expected.sourceFingerprint !== revisionFingerprint(beforeTracks)) throw new Error("All-score fingerprint changed; read and plan again");
            if (!Array.isArray(params.staves)||!params.staves.length||!Array.isArray(params.notes)) throw new Error("Nonempty staves and notes arrays required");
            for (var si=0;si<curScore.nstaves;si++) beforeStates.push(tabStaffState(si));
            for (var pi=0;pi<params.staves.length;pi++) {
                var request=params.staves[pi], staff=voiceInteger(request.staff,0,curScore.nstaves-1,"staff");
                if(requested[staff]) throw new Error("Duplicate target staff");
                if(request.staffTypeId!==6&&request.staffTypeId!==7) throw new Error("Only six-string common/full TAB presets are supported");
                var fields=["staff","staffTypeId","expectedInstrumentId","expectedRawTuning","expectedTransposeChromatic","expectedEffectiveTuning"];
                if(request.replaceInstrumentId!==undefined) fields.push("replaceInstrumentId");
                pedalObjectKeys(request,fields,"staff request");
                var old=beforeStates[staff];
                if(old.instrumentId!==request.expectedInstrumentId || old.transposeChromatic!==request.expectedTransposeChromatic || JSON.stringify(old.rawTuning)!==JSON.stringify(request.expectedRawTuning)) throw new Error("Instrument or string tuning changed on staff "+staff);
                if(old.instrumentCount!==1) throw new Error("Instrument changes need a separate fingering plan");
                if(old.capo.active) throw new Error("Active capo needs a separate fingering plan");
                if(request.replaceInstrumentId!==undefined) {
                    if(request.replaceInstrumentId!=="guitar-nylon") throw new Error("Calibration currently only supports the standard non-transposing nylon guitar template");
                    if(typeof curScore.replaceInstrument!=="function") throw new Error("replaceInstrument API required");
                    replacementParts[old.partStartStaff]=true;
                } else if(JSON.stringify(old.effectiveTuning)!==JSON.stringify(request.expectedEffectiveTuning)) throw new Error("Effective tuning is inconsistent without instrument calibration");
                if(!Array.isArray(request.expectedEffectiveTuning)||request.expectedEffectiveTuning.length!==6) throw new Error("Six explicit effective tuning pitches required");
                for(var ti=0;ti<6;ti++) voiceInteger(request.expectedEffectiveTuning[ti],0,127,"effective tuning pitch");
                requested[staff]=request;
            }
            // Replacing one instrument changes every staff in that part. All must be explicit targets.
            for(var bs=0;bs<beforeStates.length;bs++) if(replacementParts[beforeStates[bs].partStartStaff]&&!requested[bs]) throw new Error("Instrument calibration requires all staves in its part as targets");
            var staves=Object.keys(requested).map(function(k){return Number(k);}).sort(function(a,b){return a-b;});
            beforeNotes=tabNoteState(staves,measures);
            if(params.notes.length!==beforeNotes.length) throw new Error("Plan must cover every target notehead, including tied continuations");
            var nativeByKey={};
            for(var bn=0;bn<beforeNotes.length;bn++) {
                var oldNote=beforeNotes[bn], oldKey=tabNoteKey(oldNote);
                if(nativeByKey[oldKey]) throw new Error("Ambiguous unison note");
                nativeByKey[oldKey]=oldNote;
            }
            var stringUse={};
            for(var ni=0;ni<params.notes.length;ni++) {
                var n=params.notes[ni]; pedalObjectKeys(n,["staff","voice","tick","pitch","string","fret"],"note fingering");
                voiceInteger(n.staff,0,curScore.nstaves-1,"note.staff");voiceInteger(n.voice,0,3,"note.voice");
                voiceInteger(n.tick,0,params.expected.endTick-1,"note.tick");voiceInteger(n.pitch,0,127,"note.pitch");
                voiceInteger(n.string,0,5,"note.string");voiceInteger(n.fret,0,24,"note.fret");
                var key=tabNoteKey(n), current=nativeByKey[key], staffRequest=requested[n.staff];
                if(!current||!staffRequest||noteMap[key]) throw new Error("Unknown or duplicate target note "+key);
                var frets=staffRequest.replaceInstrumentId?19:beforeStates[n.staff].frets;
                if(n.fret>frets) throw new Error("Fret exceeds native instrument range at "+key);
                if(staffRequest.expectedEffectiveTuning[5-n.string]+n.fret!==n.pitch) throw new Error("Fingering changes pitch at "+key);
                var stringKey=[n.staff,n.tick,n.string].join(":");
                if(stringUse[stringKey]) throw new Error("Two simultaneous notes occupy the same string at "+stringKey);
                stringUse[stringKey]=true;noteMap[key]=n;
                var nativeNote=revisionNativeNote(n.staff,n.voice,n.tick,n.pitch);
                if(nativeNote.tuning) throw new Error("Microtonal notes require a separate plan");
                prepared.push({note:nativeNote,desired:n});
            }
            for(var oi=0;oi<beforeNotes.length;oi++) {
                var oldNote=beforeNotes[oi], now=noteMap[tabNoteKey(oldNote)];
                if(oldNote.tieForward) {
                    var next=noteMap[[Math.floor(oldNote.tieForwardTrack/4),oldNote.tieForwardTrack%4,oldNote.tieForwardTick,oldNote.pitch].join(":")];
                    if(!next||next.string!==now.string||next.fret!==now.fret) throw new Error("A tie chain changes string/fret");
                }
            }
            // Check staff type/tuning/capo throughout the score before touching it.
            for(var sj=0;sj<staves.length;sj++) for(var mi=0;mi<measures.length;mi++) {
                var sidx=staves[sj], st=curScore.staves[sidx], frac=fraction(measures[mi].startTick,division*4);
                if(st.capo(frac).active) throw new Error("A later capo change is unsupported");
                if(st.transpose(frac).chromatic!==beforeStates[sidx].transposeChromatic) throw new Error("A later transposition change is unsupported");
                if(st.isTabStaff(frac)!==beforeStates[sidx].isTab||st.lines(frac)!==beforeStates[sidx].lines) throw new Error("A staff-type change is unsupported");
            }
            var spans=revisionNonTieSpanners(revisionParts(),{});
            for(var sp=0;sp<spans.length;sp++) if(spans[sp].name==="Ottava"&&(requested[Math.floor(spans[sp].track/4)]||requested[Math.floor(spans[sp].track2/4)])) throw new Error("Ottava transposition requires separate fretting verification");
            beforeSpanners=JSON.stringify(spans);
            beforeTexts=staffTextSnapshotSignature(staffTextAnnotationSnapshot(measures));
        } catch(e) { return {error:e.toString()}; }
        return executeWithUndo(function() {
            var replaced={};
            for(var si=0;si<params.staves.length;si++) {
                var request=params.staves[si], staff=request.staff, old=beforeStates[staff];
                if(request.replaceInstrumentId&&!replaced[old.partStartStaff]) {
                    var part=curScore.staves[staff].part;
                    curScore.replaceInstrument(part,request.replaceInstrumentId);
                    curScore.setInstrumentName(part,fraction(0,1),old.longName);
                    curScore.setInstrumentAbbreviature(part,fraction(0,1),old.shortName);
                    var channels=part.instrumentAtTick(fraction(0,1)).channels;
                    if(channels.length!==old.channels.length) throw new Error("Template channel count differs; calibration rolled back");
                    for(var ci=0;ci<channels.length;ci++) {
                        if(channels[ci].name!==old.channels[ci].name) throw new Error("Template channel names differ; calibration rolled back");
                        channels[ci].midiProgram=old.channels[ci].midiProgram;channels[ci].midiBank=old.channels[ci].midiBank;
                        // These change only the newly substituted Instrument. Undo restores the untouched old Instrument.
                        channels[ci].volume=old.channels[ci].volume;channels[ci].pan=old.channels[ci].pan;
                        channels[ci].chorus=old.channels[ci].chorus;channels[ci].reverb=old.channels[ci].reverb;
                    }
                    replaced[old.partStartStaff]=true;
                }
            }
            for(var tsi=0;tsi<params.staves.length;tsi++) {
                var r=params.staves[tsi];curScore.setStaffType(curScore.staves[r.staff],r.staffTypeId);
            }
            for(var pn=0;pn<prepared.length;pn++) {prepared[pn].note.string=prepared[pn].desired.string;prepared[pn].note.fret=prepared[pn].desired.fret;}
            curScore.doLayout(fraction(0,1),fraction(params.expected.endTick,division*4));
            revisionExpected(params.expected,revisionMeasures());
            if(JSON.stringify(revisionTracks(sources,revisionMeasures(),false))!==JSON.stringify(beforeTracks)) throw new Error("Notes, timing, spelling, ties, velocities or rests changed; TAB conversion rolled back");
            if(JSON.stringify(revisionNonTieSpanners(revisionParts(),{}))!==beforeSpanners) throw new Error("A non-tie spanner changed; TAB conversion rolled back");
            if(staffTextSnapshotSignature(staffTextAnnotationSnapshot(revisionMeasures()))!==beforeTexts) throw new Error("Staff text changed; TAB conversion rolled back");
            for(var vi=0;vi<prepared.length;vi++) if(prepared[vi].note.string!==prepared[vi].desired.string||prepared[vi].note.fret!==prepared[vi].desired.fret) throw new Error("MuseScore revised explicit fingering; conversion rolled back");
            var after=[];
            for(var fs=0;fs<curScore.nstaves;fs++) {
                var current=tabStaffState(fs), req=requested[fs];
                if(req) {
                    if(!current.isTab||current.lines!==6||JSON.stringify(current.effectiveTuning)!==JSON.stringify(req.expectedEffectiveTuning)) throw new Error("TAB type/tuning did not take effect");
                    if(current.longName!==beforeStates[fs].longName||current.shortName!==beforeStates[fs].shortName||JSON.stringify(current.channels)!==JSON.stringify(beforeStates[fs].channels)) throw new Error("Instrument names or channel settings changed");
                    after.push(current);
                } else if(JSON.stringify(current)!==JSON.stringify(beforeStates[fs])) throw new Error("An unrelated staff changed");
            }
            return {success:true,staves:after,noteheads:prepared.length,sourceFingerprint:revisionFingerprint(beforeTracks),message:"Six-string TAB type and all explicit fingerings applied natively in one undo command; musical notes and spanners preserved"};
        });
    }


    // END PRESENT NOTATION REVISION

    // Opt-in: see autoConnect in MuseScoreBridgeState.js.
    function startBridgeIfConfigured() {
        if (BridgeState.autoConnect !== true || !curScore) return;
        // Running the plugin again (the menu) must keep a working connection.
        if (BridgeState.activeBridge && BridgeState.activeBridge.bridgeRunning) return;
        startBridge("autoConnect setting");
    }

    function openDockAfterPageInit() {
        if (curScore && !addPluginToDock()) {
            console.warn("MuseScore MCP could not open the MCP tab in the left sidebar");
        }
        startBridgeIfConfigured();
    }

    onRun: {
        // NotationPage.onInited schedules pageModel.init with Qt.callLater.
        // Opening from Home can run this hook before that registers the dock actions.
        Qt.callLater(root.openDockAfterPageInit);
    }

    Component.onDestruction: shutdown()
}
