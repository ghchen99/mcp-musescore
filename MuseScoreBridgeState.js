.pragma library

// Shared by every invocation of this plugin in one MuseScore QML engine.
// The broker uses an instance ID, not the (possibly duplicated) score title.
var activeBridge = null;
var instanceId = makeId("musescore");
var currentScore = null;
var scoreId = null;

function makeId(prefix) {
    return prefix + "-" + Date.now().toString(36) + "-"
        + Math.random().toString(36).slice(2) + "-"
        + Math.random().toString(36).slice(2);
}

function observeScore(score) {
    if (!score) {
        currentScore = null;
        scoreId = null;
        return null;
    }

    // curScore creates a fresh JS wrapper on each access. ScoreElement.is()
    // compares the underlying MuseScore object; JS identity does not.
    var sameScore = false;
    if (currentScore) {
        try {
            sameScore = score.is(currentScore);
        } catch (e) {
            sameScore = false;
        }
    }
    if (!sameScore) {
        currentScore = score;
        scoreId = makeId("score");
    }
    return scoreId;
}
