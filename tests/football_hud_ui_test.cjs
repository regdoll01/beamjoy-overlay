// Exercises the real Football HUD controller, animation tokens, template and EN/RU keys.
// Run: node tests/football_hud_ui_test.cjs
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const root = path.resolve(__dirname, "..", "BeamJoyClient");
const read = (rel) => fs.readFileSync(path.join(root, rel), "utf8");
const source = read("ui/modModules/beamjoy/windows/footballHud/app.js");
const html = read("ui/modModules/beamjoy/windows/footballHud/app.html");
const parseLocale = (rel) => JSON.parse(read(rel).split(/\r?\n/).filter((line) => !/^\s*\/\//.test(line)).join("\n"));
const en = parseLocale("beamjoy_locales/en-US.json");
const ru = parseLocale("beamjoy_locales/ru_RU.json");
let passed = 0;
function check(label, ok) {
    if (!ok) throw new Error(`FAIL ${label}`);
    passed++;
    console.log(`PASS  ${label}`);
}

let component;
const angular = { module: () => ({ component: (_, definition) => { component = definition; } }) };
vm.runInNewContext(source, { angular, Number, Math, Set, Array, String, JSON });
const listeners = new Map();
const rootScope = { $on: (name, callback) => {
    if (!listeners.has(name)) listeners.set(name, new Set());
    listeners.get(name).add(callback);
    return () => listeners.get(name).delete(callback);
} };
const emit = (name, data) => {
    for (const callback of Array.from(listeners.get(name) || [])) callback({}, data);
};
const destroyHandlers = [];
const scope = { $on: (name, callback) => { if (name === "$destroy") destroyHandlers.push(callback); } };
const requests = [];
const ctrl = {};
component.controller.call(ctrl, rootScope, scope, { send: (name) => requests.push(name) });
ctrl.$onInit();
check("init requests HUD and starts inactive", requests.length === 1 && requests[0] === "BJFootballHudRequest" && !ctrl.data.active);

const snapshot = (state, more = {}) => ({ active: true, sessionId: "match-1", state, arenaName: "Arena", score: [0, 0], ...more });
emit("BJFootballHud", snapshot("LOBBY", { readyCount: 1, participantCount: 2 }));
check("LOBBY readiness", ctrl.data.active && ctrl.data.state === "LOBBY" && ctrl.data.readyCount === 1 && ctrl.data.participantCount === 2);
const lobbyPhase = ctrl.phaseAnimToken;
emit("BJFootballHud", snapshot("LOBBY", { readyCount: 2, participantCount: 2 }));
check("same phase does not restart phase animation", ctrl.phaseAnimToken === lobbyPhase);

emit("BJFootballHud", snapshot("COUNTDOWN", { countdownSecondsLeft: 3 }));
check("COUNTDOWN starts without a false pulse", ctrl.data.countdownSecondsLeft === 3 && ctrl.countdownPulseToken === 0 && ctrl.phaseAnimToken === lobbyPhase + 1);
emit("BJFootballHud", snapshot("COUNTDOWN", { countdownSecondsLeft: 3.8 }));
check("fractional update in same second does not pulse", ctrl.data.countdownSecondsLeft === 3 && ctrl.countdownPulseToken === 0);
emit("BJFootballHud", snapshot("COUNTDOWN", { countdownSecondsLeft: 2 }));
check("changed countdown digit pulses", ctrl.countdownPulseToken === 1);
emit("BJFootballHud", snapshot("COUNTDOWN", { countdownSecondsLeft: 1 }));
check("consecutive countdown digits alternate pulse", ctrl.countdownPulseToken === 2);

emit("BJFootballHud", snapshot("PLAY", { score: [1, 0], matchSecondsLeft: 85 }));
check("PLAY shows score and clock without first-snapshot pop", ctrl.data.score[0] === 1 && ctrl.formatTime(ctrl.data.matchSecondsLeft) === "1:25" && ctrl.scorePopToken === 0);
emit("BJFootballHud", snapshot("PLAY", { score: [1, 0], matchSecondsLeft: 84 }));
check("clock-only snapshot does not pop score", ctrl.scorePopToken === 0);
emit("BJFootballHud", snapshot("PLAY", { score: [2, 0], lastGoal: { scorerName: "Driver", ownGoal: false } }));
check("real goal pops score and highlights lastGoal", ctrl.scorePopToken === 1 && ctrl.goalHighlightToken === 1 && !ctrl.data.lastGoal.ownGoal);
emit("BJFootballHud", snapshot("PLAY", { score: [2, 0], lastGoal: { scorerName: "Driver", ownGoal: false }, goalResetSecondsLeft: 3, resetReason: "goal" }));
check("repeat goal snapshot does not animate and goal reset is retained", ctrl.scorePopToken === 1 && ctrl.goalHighlightToken === 1 && ctrl.data.goalResetSecondsLeft === 3 && ctrl.data.resetReason === null);
emit("BJFootballHud", snapshot("PLAY", { score: [2, 1], lastGoal: { scorerName: "Other", ownGoal: true }, goalResetSecondsLeft: 2, resetReason: "outOfBounds", kickoffFreezeSecondsLeft: 1, respawnSecondsLeft: 4 }));
check("own goal and out-of-bounds reset", ctrl.scorePopToken === 2 && ctrl.goalHighlightToken === 2 && ctrl.data.lastGoal.ownGoal && ctrl.data.resetReason === "outOfBounds" && ctrl.data.kickoffFreezeSecondsLeft === 1 && ctrl.data.respawnSecondsLeft === 4);
emit("BJFootballHud", snapshot("PLAY", { score: [3, 1], lastGoal: { scorerName: "Other", ownGoal: true, seq: 2 } }));
check("new goal sequence highlights even with the same scorer", ctrl.goalHighlightToken === 3 && ctrl.scorePopToken === 3);
emit("BJFootballHud", snapshot("PLAY", { score: [4, 1], lastGoal: { scorerID: 7, scorerName: "Other", ownGoal: true, seq: 1, at: 100, team: 1, score: [4, 1] } }));
check("first report with per-reporter seq highlights goal", ctrl.goalHighlightToken === 4);
emit("BJFootballHud", snapshot("PLAY", { score: [5, 1], lastGoal: { scorerID: 7, scorerName: "Other", ownGoal: true, seq: 1, at: 101, team: 1, score: [5, 1] } }));
check("same scorer and seq from another reporter still highlights distinct goal", ctrl.goalHighlightToken === 5 && ctrl.scorePopToken === 5);

emit("BJFootballHud", snapshot("FINISHED", { score: [2, 1], winner: 1 }));
check("FINISHED winner and phase change", ctrl.data.winner === 1 && ctrl.data.state === "FINISHED" && ctrl.scorePopToken === 0);
emit("BJFootballHud", snapshot("FINISHED", { score: [2, 2], winner: "draw" }));
check("FINISHED draw and changed score", ctrl.data.winner === "draw" && ctrl.scorePopToken === 1);
emit("BJFootballHud", snapshot("FINISHED", { score: [2, 2], winner: "draw", lastGoal: { scorerName: "Driver", seq: 1, at: 102, score: [2, 2] } }));
check("same-session result goal highlights", ctrl.goalHighlightToken === 1);
emit("BJFootballHud", snapshot("FINISHED", { sessionId: "match-2", score: [4, 0], winner: 1, lastGoal: { scorerName: "Driver", seq: 1, at: 103, score: [4, 0] } }));
check("same-arena new session resets score and goal animation", ctrl.data.sessionId === "match-2" && ctrl.scorePopToken === 0 && ctrl.goalHighlightToken === 0);
emit("BJFootballHud", { active: false });
check("inactive clears every display field", !ctrl.data.active && ctrl.data.state === null && ctrl.data.winner === null && ctrl.data.lastGoal === null && ctrl.data.score[0] === 0 && ctrl.data.score[1] === 0 && ctrl.data.resetReason === null && ctrl.data.goalResetSecondsLeft === 0 && ctrl.data.matchSecondsLeft === null);
emit("BJFootballHud", snapshot("PLAY", { score: [3, 0], winner: 2 }));
check("new active snapshot has no old result or score pop", ctrl.data.active && ctrl.data.score[0] === 3 && ctrl.data.winner === 2 && ctrl.scorePopToken === 0);
emit("BJFootballHud", snapshot("PLAY", { score: [null, "Infinity"], matchSecondsLeft: null, countdownSecondsLeft: null, readyCount: null }));
check("null and nonfinite values are safe", ctrl.data.score[0] === 0 && ctrl.data.score[1] === 0 && ctrl.data.matchSecondsLeft === null && ctrl.formatTime(null) === "—" && ctrl.data.readyCount === 0);

emit("BJUnload");
emit("BJFootballHud", snapshot("PLAY", { score: [9, 9] }));
check("BJUnload clears and gates late snapshots", !ctrl.data.active && ctrl.data.score[0] === 0);
ctrl.$onInit();
emit("BJFootballHud", snapshot("LOBBY"));
check("re-init requests and accepts new snapshots", requests.length === 2 && ctrl.data.active && ctrl.data.state === "LOBBY");
for (const destroy of destroyHandlers) destroy();
check("destroy unsubscribes every root listener", (listeners.get("BJFootballHud") || new Set()).size === 0 && (listeners.get("BJUnload") || new Set()).size === 0);
emit("BJFootballHud", snapshot("PLAY"));
check("destroyed HUD stays inactive", !ctrl.data.active);

for (const name of ["phase-in-a", "phase-in-b", "countdown-pulse-a", "countdown-pulse-b", "score-pop-a", "score-pop-b", "goal-highlight-a", "goal-highlight-b"]) {
    check(`${name} keyframe exists`, html.includes(`@keyframes football-${name}`));
}
check("template binds all four animation tokens", ["phaseAnimToken", "countdownPulseToken", "scorePopToken", "goalHighlightToken"].every((token) => html.includes(`$ctrl.${token}`)));
check("reduced motion and long text wrapping", html.includes("prefers-reduced-motion: reduce") && html.includes("animation: none !important") && html.includes("overflow-wrap: anywhere"));
check("all four phases and result variants have template paths", ["LOBBY", "COUNTDOWN", "PLAY", "FINISHED", "winner === 'draw'", "lastGoal.ownGoal", "resetReason === 'outOfBounds'"].every((part) => html.includes(part)));

const prefix = "beamjoy.window.footballHud.";
const enKeys = Object.keys(en).filter((key) => key.startsWith(prefix)).sort();
const ruKeys = Object.keys(ru).filter((key) => key.startsWith(prefix)).sort();
check("EN/RU footballHud keys are symmetric and nonempty", enKeys.length >= 12 && JSON.stringify(enKeys) === JSON.stringify(ruKeys) && enKeys.every((key) => en[key] && ru[key]));
for (const key of ["title", "state.LOBBY", "state.COUNTDOWN", "state.PLAY", "state.FINISHED", "goalReset", "outOfBounds", "kickoffFreeze", "respawn", "lastGoal", "ownGoal", "winner"]) {
    check(`${key} has translations`, en[`${prefix}${key}`] && ru[`${prefix}${key}`]);
}
console.log(`\nPASS Football HUD UI checks (${passed} checks)`);
