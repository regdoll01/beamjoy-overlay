// Exercises the real Avalanche HUD Angular controller, CSS animations/tokens, and EN/RU locales.
// Run: node tests/avalanche_hud_ui_test.cjs
const fs = require("fs");
const path = require("path");
const vm = require("vm");

const root = path.resolve(__dirname, "..", "BeamJoyClient");
const read = (rel) => fs.readFileSync(path.join(root, rel), "utf8");
const source = read("ui/modModules/beamjoy/windows/avalancheHud/app.js");
const html = read("ui/modModules/beamjoy/windows/avalancheHud/app.html");
const enRaw = fs.readFileSync(path.join(root, "beamjoy_locales/en-US.json"));
const ruRaw = fs.readFileSync(path.join(root, "beamjoy_locales/ru_RU.json"));
const parseLocale = (buf) => JSON.parse(
    buf.toString("utf8").split(/\r?\n/).filter((l) => !/^\s*\/\//.test(l)).join("\n")
);
const en = parseLocale(enRaw);
const ru = parseLocale(ruRaw);

let passed = 0;
function check(label, ok) {
    if (!ok) throw new Error(`FAIL ${label}`);
    passed++;
    console.log(`PASS  ${label}`);
}

// Controlled fake clock and $interval so display timer lifecycle is deterministic.
let fakeNowMs = 1_700_000_000_000;
class FakeDate {
    static now() { return fakeNowMs; }
}

let nextTimerId = 1;
const activeTimers = new Map();
const interval = (fn, ms) => {
    const id = nextTimerId++;
    activeTimers.set(id, { fn, ms });
    return id;
};
interval.cancel = (id) => { activeTimers.delete(id); };
const tickTimers = (advanceMs) => {
    fakeNowMs += advanceMs;
    for (const timer of Array.from(activeTimers.values())) {
        timer.fn();
    }
};

let component;
const angular = { module: () => ({ component: (_, def) => { component = def; } }) };
vm.runInNewContext(source, { angular, Date: FakeDate, Number, Math, Set, Array, String });

const rootHandlers = new Map();
const rootScope = {
    $on: (name, cb) => {
        if (!rootHandlers.has(name)) rootHandlers.set(name, new Set());
        rootHandlers.get(name).add(cb);
        return () => rootHandlers.get(name).delete(cb);
    },
};
const emit = (name, payload) => {
    for (const cb of Array.from(rootHandlers.get(name) || [])) cb({}, payload);
};

const scopeDestroyHandlers = [];
const scope = { $on: (name, cb) => { if (name === "$destroy") scopeDestroyHandlers.push(cb); } };

const sends = [];
const store = {
    players: { self: { playerID: 1, playerName: "Driver One" } },
    send: (name, args) => sends.push({ name, args }),
};
const nowService = {
    avalanche: null,
    requestAvalancheState: () => store.send("BJAvalancheStateRequest"),
};

const ctrl = {};
component.controller.call(ctrl, rootScope, scope, interval, store, nowService);
ctrl.$onInit();

check("onInit requests current snapshot", sends.length === 1 && sends[0].name === "BJAvalancheStateRequest");
check("initially hidden with no active interval", ctrl.visible === false && activeTimers.size === 0);

// INACTIVE and LOBBY remain hidden.
emit("BJAvalancheState", {
    sessionId: "s1",
    phase: "INACTIVE",
    participants: [{ playerID: 1, playerName: "Driver One" }],
});
check("INACTIVE hides HUD", ctrl.visible === false && activeTimers.size === 0);

emit("BJAvalancheState", {
    sessionId: "s1",
    phase: "LOBBY",
    participants: [{ playerID: 1, playerName: "Driver One" }],
});
check("LOBBY hides HUD", ctrl.visible === false && activeTimers.size === 0);

// Session without self stays hidden.
emit("BJAvalancheState", {
    sessionId: "s2",
    phase: "ACTIVE",
    participants: [{ playerID: 2, playerName: "Other Driver" }],
});
check("non-participant session hides HUD", ctrl.visible === false && activeTimers.size === 0);

// PREPARING shows physical prop counts (ready/registered/planned), players ready, localized reason.
const baseSec = Math.floor(fakeNowMs / 1000);
emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s1",
    round: 1,
    phase: "PREPARING",
    trackId: "Bumps",
    difficulty: "medium",
    propCounts: { planned: 4, registered: 2, ready: 1, released: 0 },
    participantReadyCount: 1,
    participantTotalCount: 2,
    statusReason: "network_registration_pending",
    serverTime: baseSec + 10, // +10s server clock offset
    participants: [
        { playerID: 1, playerName: "Driver One", status: "RACING" },
        { playerID: 2, playerName: "Driver Two", status: "RACING" },
    ],
});
check("PREPARING visible with honest propCounts",
    ctrl.visible === true && ctrl.phase === "PREPARING" &&
    ctrl.propCounts.ready === 1 && ctrl.propCounts.registered === 2 && ctrl.propCounts.planned === 4);
check("PREPARING shows participant readiness and localized reason key",
    ctrl.participantReadyCount === 1 && ctrl.participantTotalCount === 2 &&
    ctrl.reasonKey === "beamjoy.window.avalancheHud.reason.network_registration_pending");
check("PREPARING does not start display interval", activeTimers.size === 0);

// COUNTDOWN uses server clock offset and single display interval, pulses on second change.
emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s1",
    round: 1,
    phase: "COUNTDOWN",
    trackId: "Bumps",
    difficulty: "medium",
    countdownEndsAt: baseSec + 13, // 3s left given serverTime = baseSec + 10
    serverTime: baseSec + 10,
    participantReadyCount: 2,
    participantTotalCount: 2,
    participants: [
        { playerID: 1, playerName: "Driver One", status: "RACING" },
        { playerID: 2, playerName: "Driver Two", status: "RACING" },
    ],
});
check("COUNTDOWN derives 3s from countdownEndsAt - serverTime with clock offset",
    ctrl.visible === true && ctrl.phase === "COUNTDOWN" && ctrl.countdownSecondsLeft === 3 && activeTimers.size === 1);
const initialPulse = ctrl.countdownPulse;
tickTimers(1100);
check("COUNTDOWN ticks down and flips pulse class",
    ctrl.countdownSecondsLeft === 2 && ctrl.countdownPulse !== initialPulse);

// COUNTDOWN -> ACTIVE shows GO banner briefly, computes elapsed, rank/tie/progress/distance.
emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s1",
    round: 1,
    phase: "ACTIVE",
    trackId: "Bumps",
    difficulty: "hard",
    phaseStartedAt: baseSec + 14,
    serverTime: baseSec + 14,
    rankedCount: 0,
    participantTotalCount: 2,
    participants: [
        { playerID: 1, playerName: "Driver One", status: "RACING" },
        { playerID: 2, playerName: "Driver Two", status: "RACING" },
    ],
});
check("COUNTDOWN -> ACTIVE shows GO banner and leaves missing rank/progress as null",
    ctrl.phase === "ACTIVE" && ctrl.goVisible === true &&
    ctrl.rank === null && ctrl.rankLabel() === "—" &&
    ctrl.progressPercent() === null && ctrl.distanceLabel() === null);
check("legacy ACTIVE snapshot without deadline keeps elapsed-time fallback",
    ctrl.remainingSeconds === null && ctrl.elapsedSeconds === 0);

tickTimers(1500);
check("GO banner hides automatically after duration and elapsed advances",
    ctrl.goVisible === false && ctrl.elapsedSeconds >= 1);

emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s1",
    round: 1,
    phase: "ACTIVE",
    trackId: "Bumps",
    difficulty: "hard",
    phaseStartedAt: baseSec + 14,
    serverTime: baseSec + 18,
    roundEndsAt: baseSec + 78,
    rankedCount: 2,
    participantTotalCount: 2,
    localProgress: { progress: 0.4, distanceToFinish: 300 },
    participants: [
        { playerID: 1, playerName: "Driver One", status: "RACING", rank: 1, tied: true, progress: 0.25, distanceToFinish: 375 },
        { playerID: 2, playerName: "Driver Two", status: "RACING", rank: 1, tied: true, progress: 0.25, distanceToFinish: 375 },
    ],
});
check("ACTIVE displays authoritative rank/tie and local progress/distance",
    ctrl.rank === 1 && ctrl.rankTied === true && ctrl.rankLabel() === "#1" &&
    ctrl.progressPercent() === 40 && ctrl.distanceLabel() === 300);
check("ACTIVE derives remaining time from server deadline", ctrl.remainingSeconds === 60
    && ctrl.formatTime(ctrl.remainingSeconds) === "1:00"
    && html.includes("$ctrl.remainingSeconds !== null ? $ctrl.remainingSeconds : $ctrl.elapsedSeconds"));

emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s1",
    round: 1,
    phase: "ACTIVE",
    trackId: "Bumps",
    difficulty: "hard",
    phaseStartedAt: baseSec + 14,
    serverTime: baseSec + 19,
    roundEndsAt: baseSec + 78,
    rankedCount: 2,
    participantTotalCount: 2,
    localProgress: { progress: 0.5, distanceToFinish: 250 },
    participants: [
        { playerID: 1, playerName: "Driver One", status: "RACING", rank: 1, tied: false },
        { playerID: 2, playerName: "Driver Two", status: "RACING", rank: 2, tied: false },
    ],
});
tickTimers(100);
check("ACTIVE interpolates displayProgress smoothly toward target",
    ctrl.displayProgress > 0.4 && ctrl.displayProgress < 0.5);
tickTimers(60000);
check("ACTIVE remaining time is clamped at zero after deadline",
    ctrl.remainingSeconds === 0 && ctrl.formatTime(ctrl.remainingSeconds) === "0:00");

// RESULTS shows winner, time, return counts and stops timer.
emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s1",
    round: 1,
    phase: "RESULTS",
    trackId: "Bumps",
    winner: { playerID: 1, playerName: "Driver One" },
    winnerTimeMs: 12450,
    returnReadyCount: 1,
    returnTotalCount: 2,
    cleanupPending: false,
    participants: [
        { playerID: 1, playerName: "Driver One", status: "FINISHED" },
        { playerID: 2, playerName: "Driver Two", status: "RACING" },
    ],
});
check("RESULTS shows winner, time, returnState and cancels interval",
    ctrl.phase === "RESULTS" && ctrl.winnerName === "Driver One" &&
    Math.abs(ctrl.winnerTimeSeconds - 12.45) < 0.001 &&
    ctrl.returnReadyCount === 1 && ctrl.returnTotalCount === 2 &&
    activeTimers.size === 0);
emit("BJAvalancheState", {
    sessionId: "s1", round: 1, phase: "RESULTS", statusReason: "round_timeout",
    participants: [{ playerID: 1, playerName: "Driver One", status: "DNF" }],
});
check("RESULTS translates round timeout and shows its note",
    ctrl.reasonKey === "beamjoy.window.avalancheHud.reason.round_timeout"
    && ctrl.winnerName === null && html.includes("$ctrl.reasonCode === 'round_timeout'")
    && typeof en[ctrl.reasonKey] === "string" && typeof ru[ctrl.reasonKey] === "string");

// BJUnload hides HUD cleanly and ignores late BJAvalancheState snapshots until re-init.
emit("BJUnload");
check("BJUnload hides HUD", ctrl.visible === false && activeTimers.size === 0);

emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s-late",
    round: 1,
    phase: "ACTIVE",
    phaseStartedAt: baseSec + 20,
    serverTime: baseSec + 20,
    participants: [{ playerID: 1, playerName: "Driver One", status: "RACING" }],
});
check("late ACTIVE snapshot after BJUnload is ignored without starting timer",
    ctrl.visible === false && ctrl.phase === null && activeTimers.size === 0);

// Explicit re-init clears unloaded state and resumes accepting snapshots.
ctrl.$onInit();
emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s3",
    round: 1,
    phase: "COUNTDOWN",
    countdownEndsAt: baseSec + 30,
    serverTime: baseSec + 25,
    participants: [{ playerID: 1, playerName: "Driver One", status: "RACING" }],
});
check("timer active after re-init and before $destroy", ctrl.visible === true && activeTimers.size === 1);
for (const fn of scopeDestroyHandlers) fn();
check("$destroy cancels timer and unsubscribes all $rootScope listeners",
    activeTimers.size === 0 &&
    (rootHandlers.get("BJAvalancheState") || new Set()).size === 0 &&
    (rootHandlers.get("BJUpdateSelf") || new Set()).size === 0 &&
    (rootHandlers.get("BJUnload") || new Set()).size === 0);

emit("BJAvalancheState", {
    snapshotVersion: 1,
    sessionId: "s4",
    round: 1,
    phase: "ACTIVE",
    participants: [{ playerID: 1, playerName: "Driver One", status: "RACING" }],
});
check("destroyed controller ignores further snapshots", ctrl.visible === true && ctrl.phase === "COUNTDOWN" && activeTimers.size === 0);

// Static footballHud visual parity & animation checks.
check("template uses footballHud top-center box, width, background, border and font",
    html.includes("top: clamp(68px, 8vh, 100px)") &&
    html.includes("width: min(390px, calc(100vw - 32px))") &&
    html.includes("background: rgba(8, 12, 20, 0.82)") &&
    html.includes("border: 1px solid rgba(255, 255, 255, 0.18)") &&
    html.includes("@media (max-width: 600px)"));
check("template includes lightweight CSS animations and progress transition",
    html.includes("@keyframes av-phase-in") &&
    html.includes("@keyframes av-countdown-pulse-a") &&
    html.includes("@keyframes av-go-pop") &&
    html.includes("transition: width 220ms linear"));

// Locale hygiene and EN/RU symmetry for all avalancheHud keys.
check("locales have no UTF-8 BOM and use LF only",
    !enRaw.subarray(0, 3).equals(Buffer.from([0xef, 0xbb, 0xbf])) &&
    !ruRaw.subarray(0, 3).equals(Buffer.from([0xef, 0xbb, 0xbf])) &&
    !enRaw.includes(0x0d) && !ruRaw.includes(0x0d));

const enKeys = Object.keys(en).filter((k) => k.startsWith("beamjoy.window.avalancheHud.")).sort();
const ruKeys = Object.keys(ru).filter((k) => k.startsWith("beamjoy.window.avalancheHud.")).sort();
check("EN and RU avalancheHud locale keys are symmetric and non-empty",
    enKeys.length >= 25 &&
    JSON.stringify(enKeys) === JSON.stringify(ruKeys) &&
    enKeys.every((k) => typeof en[k] === "string" && en[k].length > 0 && typeof ru[k] === "string" && ru[k].length > 0));

console.log(`\nPASS Avalanche HUD UI checks (${passed} checks)`);
