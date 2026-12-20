// Exercises the real Escort HUD controller and its template contract.
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const root = path.resolve(__dirname, "..", "BeamJoyClient");
const read = (file) => fs.readFileSync(path.join(root, file), "utf8");
const source = read("ui/modModules/beamjoy/windows/escortHud/app.js");
const html = read("ui/modModules/beamjoy/windows/escortHud/app.html");
const locale = (lang) => JSON.parse(read("beamjoy_locales/" + lang + ".json")
    .split(/\r?\n/).filter((line) => !/^\s*\/\//.test(line)).join("\n"));
const en = locale("en-US");
const ru = locale("ru_RU");
let checks = 0;
const check = (name, condition) => {
    if (!condition) throw new Error("FAIL " + name);
    checks++;
};
let component;
vm.runInNewContext(source, {
    angular: { module: () => ({ component: (_, def) => { component = def; } }) },
    Number, Math, Set, Object, String,
});
const handlers = new Map();
const rootScope = { $on: (name, cb) => {
    if (!handlers.has(name)) handlers.set(name, new Set());
    handlers.get(name).add(cb);
    return () => handlers.get(name).delete(cb);
} };
const emit = (name, data) => {
    for (const cb of Array.from(handlers.get(name) || [])) cb({}, data);
};
let destroy;
let requests = 0;
const ctrl = {};
component.controller.call(ctrl, rootScope, {
    $on: (name, cb) => { if (name === "$destroy") destroy = cb; },
}, { send: (name) => { if (name === "BJEscortHudRequest") requests++; } });
ctrl.$onInit();
check("init request and hidden state", requests === 1 && !ctrl.active);
const push = (state, data = {}) => emit("BJEscortHud", { active: true, state, id: "round", ...data });
push("LOBBY", { readyCount: 2, participantCount: 3 });
check("lobby readiness", ctrl.state === "LOBBY" && ctrl.readyCount === 2 && ctrl.participantCount === 3);
for (const value of [0, 1, 4, 3]) {
    const before = ctrl.countdownPulseToken;
    push("COUNTDOWN", { countdownSecondsLeft: value });
    check("countdown pulse " + value, ctrl.countdownSecondsLeft === value && ctrl.countdownPulseToken === before + 1);
}
const stablePulse = ctrl.countdownPulseToken;
push("COUNTDOWN", { countdownSecondsLeft: 3 });
check("same countdown does not pulse", ctrl.countdownPulseToken === stablePulse);
for (const role of ["cargo", "delivery", "interception"]) {
    push("ESCORT", { role, cargoSpeedKmh: 45, cargoMinSpeed: 30, roundSecondsLeft: 90 });
    check(role + " role", ctrl.role === role && ctrl.isCargo === (role === "cargo") && ctrl.roundSecondsLeft === 90);
}
push("ESCORT", { role: "cargo", cargoSpeedLow: true, cargoSpeedKmh: 12 });
check("cargo low speed", ctrl.cargoSpeedLow && ctrl.cargoSpeedKmh === 12);
push("ESCORT", { role: "cargo", cargoSpeedLow: false, cargoSpeedKmh: 40 });
check("cargo normal speed", !ctrl.cargoSpeedLow && ctrl.cargoSpeedKmh === 40);
push("ESCORT", { role: "interception", myDistToCargo: 145 });
check("interceptor distance", ctrl.myDistToCargo === 145);
push("ESCORT", { role: "interception", myDistToCargo: null, eliminated: true });
check("eliminated and null distance", ctrl.eliminated && ctrl.myDistToCargo === null);
push("ESCORT", { cargoDisplayName: "Cargo Driver", escortElapsedMs: 123000, overtimeSecondsLeft: 12 });
check("spectator route and overtime", ctrl.role === null && ctrl.spectatingCargoName === "Cargo Driver" &&
    ctrl.escortElapsedMs === 123000 && ctrl.roundSecondsLeft === null && ctrl.overtimeSecondsLeft === 12);
push("ESCORT", { roundSecondsLeft: 5, escortElapsedMs: 9000 });
check("timed clock", ctrl.roundSecondsLeft === 5 && ctrl.formatTime(5000) === "0:05");
const reasons = ["cargoDestroyed", "cargoLeft", "cargoSurvived", "debug", "delivered",
    "deliveredOvertime", "deliveryWipedOut", "interceptionWipedOut", "speedTimeout"];
for (const winner of ["delivery", "interception"]) {
    for (const reason of reasons) {
        push("FINISHED", { winner, winReason: reason });
        check("finished " + winner + " " + reason, ctrl.winner === winner &&
            ctrl.winReasonKey === "beamjoy.window.main.tabs.escort.reason." + reason);
    }
}
push("FINISHED", { winner: "delivery", winReason: "unexpected_code" });
check("unknown reason fallback", ctrl.winReasonKey === null && ctrl.winReason === "unexpected_code");
emit("BJEscortHud", { active: false });
check("inactive clears all", !ctrl.active && ctrl.state === null && ctrl.role === null &&
    ctrl.winner === null && ctrl.winReason === null && !ctrl.eliminated && ctrl.roundSecondsLeft === null);
push("ESCORT", { role: "cargo" });
emit("BJUnload");
push("ESCORT", { role: "interception" });
push("FINISHED", { winner: "delivery" });
check("unload ignores late events", !ctrl.active && ctrl.role === null && ctrl.winner === null);
ctrl.$onInit();
push("ESCORT", { role: "delivery" });
check("reinit restores events", requests === 2 && ctrl.role === "delivery");
destroy();
check("destroy unsubscribes root listeners", handlers.get("BJEscortHud").size === 0 &&
    handlers.get("BJUnload").size === 0);
for (const key of Object.keys(en).filter((key) => key.startsWith("beamjoy.window.escortHud."))) {
    check("RU locale " + key, Object.hasOwn(ru, key));
}
for (const key of Object.keys(ru).filter((key) => key.startsWith("beamjoy.window.escortHud."))) {
    check("EN locale " + key, Object.hasOwn(en, key));
}
for (const marker of ["phase-a", "phase-b", "pulse-a", "pulse-b", "result-a", "result-b",
    "prefers-reduced-motion", "eliminated", "reasonUnknown", "tabular-nums"]) {
    check("template " + marker, html.includes(marker));
}
check("no controller timers", !source.includes("$timeout") && !source.includes("$interval"));
console.log("PASS escort HUD UI (" + checks + " checks)");
