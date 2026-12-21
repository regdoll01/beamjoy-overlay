// Exercises the real Escort HUD controller and its template contract.
const fs = require("fs");
const path = require("path");
const vm = require("vm");
const root = path.resolve(__dirname, "..", "BeamJoyClient");
const read = (file) => fs.readFileSync(path.join(root, file), "utf8");
const source = read("ui/modModules/beamjoy/windows/escortHud/app.js");
const html = read("ui/modModules/beamjoy/windows/escortHud/app.html");
const beamjoy = read("ui/modModules/beamjoy/beamjoy.js");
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
const hasLocale = (key) => {
    check("EN has " + key, Object.hasOwn(en, key));
    check("RU has " + key, Object.hasOwn(ru, key));
};
const expectHint = (name, key, tone, params) => {
    check(name + " hintKey=" + key, ctrl.hintKey === key);
    if (tone) check(name + " hintTone=" + tone, ctrl.hintTone === tone);
    if (params !== undefined) {
        check(name + " hintParams", JSON.stringify(ctrl.hintParams) === JSON.stringify(params));
    }
    if (key) hasLocale(key);
};

// LOBBY
push("LOBBY", { readyCount: 2, participantCount: 3 });
check("lobby readiness", ctrl.state === "LOBBY" && ctrl.readyCount === 2 && ctrl.participantCount === 3 &&
    ctrl.cardTone === "tone-neutral");
expectHint("lobby waiting", "beamjoy.window.escortHud.hint.lobby.waiting", "neutral", null);
for (const role of ["cargo", "delivery", "interception"]) {
    push("LOBBY", { readyCount: 1, participantCount: 2, role });
    check("lobby tone " + role, ctrl.cardTone === "tone-" + role);
    expectHint("lobby " + role, "beamjoy.window.escortHud.hint.lobby." + role, role, null);
}

// COUNTDOWN pulses & per-role hints
for (const value of [0, 1, 4, 3]) {
    const before = ctrl.countdownPulseToken;
    push("COUNTDOWN", { countdownSecondsLeft: value });
    check("countdown pulse " + value, ctrl.countdownSecondsLeft === value && ctrl.countdownPulseToken === before + 1);
}
const stablePulse = ctrl.countdownPulseToken;
push("COUNTDOWN", { countdownSecondsLeft: 3 });
check("same countdown does not pulse", ctrl.countdownPulseToken === stablePulse);
push("COUNTDOWN", { countdownWaiting: true, countdownSecondsLeft: 3 });
check("waiting snapshot", ctrl.countdownWaiting && !ctrl.countdownChoosingOwn);
push("COUNTDOWN", { countdownChoosingOwn: true, countdownSecondsLeft: 3 });
check("vehicle choice snapshot", ctrl.countdownChoosingOwn && !ctrl.countdownWaiting);
push("COUNTDOWN", { countdownSecondsLeft: 0 });
check("GO snapshot", ctrl.countdownSecondsLeft === 0 && !ctrl.countdownWaiting && !ctrl.countdownChoosingOwn);
expectHint("countdown spectator", "beamjoy.window.escortHud.hint.countdown.spectator", "neutral", null);
check("countdown spectator tone", ctrl.cardTone === "tone-neutral");

push("COUNTDOWN", { countdownSecondsLeft: 3, role: "cargo", cargoMinSpeed: 20 });
check("countdown cargo tone", ctrl.cardTone === "tone-cargo");
expectHint("countdown cargo minSpeed", "beamjoy.window.escortHud.hint.countdown.cargoMinSpeed", "cargo", { minSpeed: 20 });
check("countdown cargo minSpeed phrasing", en["beamjoy.window.escortHud.hint.countdown.cargoMinSpeed"].includes("after the start") &&
    ru["beamjoy.window.escortHud.hint.countdown.cargoMinSpeed"].includes("После старта"));

push("COUNTDOWN", { countdownSecondsLeft: 3, role: "cargo" });
expectHint("countdown cargo no min", "beamjoy.window.escortHud.hint.countdown.cargo", "cargo", null);
check("countdown cargo no min phrasing", en["beamjoy.window.escortHud.hint.countdown.cargo"].includes("after the start") &&
    ru["beamjoy.window.escortHud.hint.countdown.cargo"].includes("После старта"));

push("COUNTDOWN", { countdownSecondsLeft: 3, role: "delivery" });
check("countdown delivery tone", ctrl.cardTone === "tone-delivery");
expectHint("countdown delivery neutral", "beamjoy.window.escortHud.hint.countdown.delivery", "delivery", null);
check("countdown delivery neutral avoids finish", !en["beamjoy.window.escortHud.hint.countdown.delivery"].includes("finish") &&
    !ru["beamjoy.window.escortHud.hint.countdown.delivery"].includes("финиш"));

push("COUNTDOWN", { countdownSecondsLeft: 3, role: "delivery", winCondition: "timed" });
expectHint("countdown delivery timed", "beamjoy.window.escortHud.hint.countdown.deliveryTimed", "delivery", null);
check("countdown delivery timed avoids finish", !en["beamjoy.window.escortHud.hint.countdown.deliveryTimed"].includes("finish") &&
    !ru["beamjoy.window.escortHud.hint.countdown.deliveryTimed"].includes("финиш"));

push("COUNTDOWN", { countdownSecondsLeft: 3, role: "delivery", winCondition: "route" });
expectHint("countdown delivery route", "beamjoy.window.escortHud.hint.countdown.deliveryRoute", "delivery", null);

push("COUNTDOWN", { countdownSecondsLeft: 3, role: "interception" });
check("countdown interception tone", ctrl.cardTone === "tone-interception");
expectHint("countdown interception", "beamjoy.window.escortHud.hint.countdown.interception", "interception", null);

// ESCORT roles, speed bar, hints
push("ESCORT", { respawnSecondsLeft: 5 });
check("respawn snapshot", ctrl.respawnSecondsLeft === 5 && !ctrl.countdownWaiting && !ctrl.countdownChoosingOwn);
push("ESCORT", { respawnSecondsLeft: 0 });
check("respawn zero visible", ctrl.respawnSecondsLeft === 0);
push("ESCORT");
check("respawn clears", ctrl.respawnSecondsLeft === null);
for (const role of ["cargo", "delivery", "interception"]) {
    push("ESCORT", { role, cargoSpeedKmh: 45, cargoMinSpeed: 30, roundSecondsLeft: 90 });
    check(role + " role", ctrl.role === role && ctrl.isCargo === (role === "cargo") && ctrl.roundSecondsLeft === 90 &&
        ctrl.cardTone === "tone-" + role);
}

// Cargo timed & route hints + speed bar states
push("ESCORT", { role: "cargo", cargoSpeedKmh: 12, cargoMinSpeed: 20, cargoSpeedLow: true, winCondition: "timed" });
check("cargo low speed", ctrl.cargoSpeedLow && ctrl.cargoSpeedKmh === 12 &&
    ctrl.cardTone === "tone-warning" && ctrl.speedBarState === "low" && ctrl.speedBarPercent === 30);
expectHint("cargo low speed timed", "beamjoy.window.escortHud.hint.escort.cargoSpeedLow", "danger", { minSpeed: 20 });

push("ESCORT", { role: "cargo", cargoSpeedKmh: 10, cargoSpeedLow: true });
expectHint("cargo low speed no min", "beamjoy.window.escortHud.hint.escort.cargoSpeedLowNoMin", "danger", null);
check("cargo no min hides speed bar", ctrl.speedBarPercent === null && ctrl.speedBarStyle === null);

push("ESCORT", { role: "cargo", cargoSpeedKmh: 24, cargoMinSpeed: 20, cargoSpeedLow: false, winCondition: "timed" });
check("cargo caution speed bar", !ctrl.cargoSpeedLow && ctrl.speedBarState === "caution" && ctrl.speedBarPercent === 60 &&
    ctrl.cardTone === "tone-cargo");
expectHint("cargo timed minSpeed", "beamjoy.window.escortHud.hint.escort.cargoMinSpeed", "cargo", { minSpeed: 20 });

push("ESCORT", { role: "cargo", cargoSpeedKmh: 40, cargoMinSpeed: 20, cargoSpeedLow: false, winCondition: "route" });
check("cargo ok speed bar", ctrl.speedBarState === "ok" && ctrl.speedBarPercent === 100);
expectHint("cargo route minSpeed", "beamjoy.window.escortHud.hint.escort.cargoRouteMinSpeed", "cargo", { minSpeed: 20 });

push("ESCORT", { role: "cargo", cargoSpeedKmh: 40, cargoSpeedLow: false, winCondition: "route" });
expectHint("cargo route no min", "beamjoy.window.escortHud.hint.escort.cargoRoute", "cargo", null);

push("ESCORT", { role: "cargo", cargoSpeedKmh: 40, cargoSpeedLow: false, winCondition: "timed" });
expectHint("cargo timed no min", "beamjoy.window.escortHud.hint.escort.cargo", "cargo", null);

push("ESCORT", { role: "cargo", cargoSpeedKmh: 99, cargoMinSpeed: 20, cargoSpeedLow: false });
check("cargo speed bar clamped at 100", ctrl.speedBarPercent === 100 && ctrl.speedBarStyle.width === "100%");

// Cargo detonated replaces legacy broadcast
push("ESCORT", { role: "cargo", cargoSpeedKmh: 0, cargoMinSpeed: 20, cargoSpeedLow: true, cargoDetonated: true });
check("cargo detonated state", ctrl.cargoDetonated === true && ctrl.cardTone === "tone-warning");
expectHint("cargo detonated clears hintKey", null, "danger", null);

// Delivery hints (timed/route, name fallback)
push("ESCORT", { role: "delivery", winCondition: "timed" });
expectHint("delivery timed no name", "beamjoy.window.escortHud.hint.escort.delivery", "delivery", null);
push("ESCORT", { role: "delivery", cargoName: "Alpha", winCondition: "timed" });
check("cargoDisplayName falls back to cargoName", ctrl.cargoDisplayName === "Alpha");
expectHint("delivery timed name", "beamjoy.window.escortHud.hint.escort.deliveryTarget", "delivery", { name: "Alpha" });
push("ESCORT", { role: "delivery", winCondition: "route" });
expectHint("delivery route no name", "beamjoy.window.escortHud.hint.escort.deliveryRoute", "delivery", null);
push("ESCORT", { role: "delivery", cargoDisplayName: "Hauler", winCondition: "route" });
expectHint("delivery route name", "beamjoy.window.escortHud.hint.escort.deliveryRouteTarget", "delivery", { name: "Hauler" });

// Interception hints & distance
push("ESCORT", { role: "interception", myDistToCargo: 145 });
check("interceptor distance", ctrl.myDistToCargo === 145);
expectHint("interception no name", "beamjoy.window.escortHud.hint.escort.interception", "interception", null);
push("ESCORT", { role: "interception", cargoDisplayName: "Hauler", myDistToCargo: 80 });
expectHint("interception name", "beamjoy.window.escortHud.hint.escort.interceptionTarget", "interception", { name: "Hauler" });

// Eliminated overrides role, overtime & speedLow
push("ESCORT", { role: "interception", myDistToCargo: null, eliminated: true, overtimeSecondsLeft: 10 });
check("eliminated and null distance", ctrl.eliminated && ctrl.myDistToCargo === null && ctrl.cardTone === "tone-warning");
expectHint("eliminated hint", "beamjoy.window.escortHud.hint.escort.eliminated", "danger", null);

// Overtime per team & spectator
push("ESCORT", { role: "cargo", cargoSpeedKmh: 40, cargoMinSpeed: 20, cargoSpeedLow: false, overtimeSecondsLeft: 12 });
check("cargo overtime tone", ctrl.cardTone === "tone-overtime" && ctrl.overtimeSecondsLeft === 12);
expectHint("cargo overtime hint", "beamjoy.window.escortHud.hint.escort.overtimeDelivery", "overtime", null);

push("ESCORT", { role: "delivery", overtimeSecondsLeft: 12 });
expectHint("delivery overtime hint", "beamjoy.window.escortHud.hint.escort.overtimeDelivery", "overtime", null);

push("ESCORT", { role: "interception", overtimeSecondsLeft: 0 });
check("overtime zero visible", ctrl.overtimeSecondsLeft === 0 && ctrl.cardTone === "tone-overtime");
expectHint("interception overtime hint", "beamjoy.window.escortHud.hint.escort.overtimeInterception", "overtime", null);

push("ESCORT", { cargoDisplayName: "Cargo Driver", escortElapsedMs: 123000, overtimeSecondsLeft: 12 });
check("spectator route and overtime", ctrl.role === null && ctrl.spectatingCargoName === "Cargo Driver" &&
    ctrl.escortElapsedMs === 123000 && ctrl.roundSecondsLeft === null && ctrl.overtimeSecondsLeft === 12 &&
    ctrl.cardTone === "tone-overtime");
expectHint("spectator overtime hint", "beamjoy.window.escortHud.hint.escort.overtimeSpectator", "overtime", null);

// Spectator without overtime
push("ESCORT", { cargoDisplayName: "Cargo Driver", escortElapsedMs: 42000 });
check("spectator tone", ctrl.cardTone === "tone-neutral");
expectHint("spectator with target", "beamjoy.window.escortHud.hint.escort.spectatorTarget", "spectator", { name: "Cargo Driver" });
push("ESCORT", { escortElapsedMs: 42000 });
expectHint("spectator no target", "beamjoy.window.escortHud.hint.escort.spectator", "spectator", null);

push("ESCORT", { roundSecondsLeft: 5, escortElapsedMs: 9000 });
check("timed clock", ctrl.roundSecondsLeft === 5 && ctrl.formatTime(5000) === "0:05");

// FINISHED outcomes & reasons
const reasons = ["cargoDestroyed", "cargoLeft", "cargoSurvived", "debug", "delivered",
    "deliveredOvertime", "deliveryWipedOut", "interceptionWipedOut", "speedTimeout"];
for (const winner of ["delivery", "interception"]) {
    for (const reason of reasons) {
        push("FINISHED", { winner, winReason: reason });
        check("finished " + winner + " " + reason, ctrl.winner === winner &&
            ctrl.winReasonKey === "beamjoy.window.main.tabs.escort.reason." + reason &&
            ctrl.outcome === null && ctrl.cardTone === "tone-neutral");
    }
}
push("FINISHED", { role: "cargo", winner: "delivery", winReason: "delivered" });
check("cargo victory", ctrl.outcome === "victory" && ctrl.cardTone === "tone-victory" &&
    ctrl.respawnSecondsLeft === null && !ctrl.countdownWaiting && !ctrl.countdownChoosingOwn);
push("FINISHED", { role: "delivery", winner: "delivery", winReason: "cargoSurvived" });
check("delivery victory", ctrl.outcome === "victory" && ctrl.cardTone === "tone-victory");
push("FINISHED", { role: "interception", winner: "delivery", winReason: "delivered" });
check("interception defeat", ctrl.outcome === "defeat" && ctrl.cardTone === "tone-defeat");
push("FINISHED", { role: "interception", winner: "interception", winReason: "cargoDestroyed" });
check("interception victory", ctrl.outcome === "victory" && ctrl.cardTone === "tone-victory");
push("FINISHED", { role: "cargo", winner: "interception", winReason: "speedTimeout" });
check("cargo defeat", ctrl.outcome === "defeat" && ctrl.cardTone === "tone-defeat");
push("FINISHED", { team: "delivery", winner: "delivery", winReason: "delivered" });
check("team-only victory fallback", ctrl.outcome === "victory" && ctrl.cardTone === "tone-victory");

push("FINISHED", { winner: "delivery", winReason: "unexpected_code" });
check("unknown reason fallback", ctrl.winReasonKey === null && ctrl.winReason === "unexpected_code");

emit("BJEscortHud", { active: false });
check("inactive clears all", !ctrl.active && ctrl.state === null && ctrl.role === null &&
    ctrl.playerTeam === null && ctrl.winner === null && ctrl.winReason === null && !ctrl.eliminated &&
    !ctrl.cargoDetonated && ctrl.roundSecondsLeft === null && ctrl.outcome === null &&
    ctrl.hintKey === null && ctrl.speedBarPercent === null && ctrl.cardTone === "tone-neutral" &&
    ctrl.respawnSecondsLeft === null && !ctrl.countdownWaiting && !ctrl.countdownChoosingOwn);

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

// EN/RU locale parity
for (const key of Object.keys(en).filter((key) => key.startsWith("beamjoy.window.escortHud."))) {
    check("RU locale " + key, Object.hasOwn(ru, key));
}
for (const key of Object.keys(ru).filter((key) => key.startsWith("beamjoy.window.escortHud."))) {
    check("EN locale " + key, Object.hasOwn(en, key));
}

// Template contract
for (const marker of ["phase-a", "phase-b", "pulse-a", "pulse-b", "result-a", "result-b",
    "hint-a", "hint-b", "prefers-reduced-motion", "eliminated", "reasonUnknown", "tabular-nums",
    "cardTone", "hud-role-badge", "hud-hint", "hud-speed-bar", "hud-outcome", "cargoDetonated",
    "pointer-events: none", "min(390px, calc(100vw - 32px))"]) {
    check("template " + marker, html.includes(marker));
}
check("no controller timers", !source.includes("$timeout") && !source.includes("$interval"));
const luaRunner = read("lua/ge/extensions/beamjoy/escortRunner.lua");
check("no legacy uiBroadcast in escortRunner", !luaRunner.includes("uiBroadcast("));
check("pushHud emits cargoDetonated", luaRunner.includes("cargoDetonated = M.cargoDetonated == true"));
check("no legacy countdown mount or import", !beamjoy.includes("<bj-escort-countdown>") &&
    !beamjoy.includes("windows/escortCountdown/app.js"));
check("HUD remains mounted", beamjoy.includes("<bj-escort-hud></bj-escort-hud>"));
check("no legacy result event or popup timer", !luaRunner.includes("finished = true") &&
    !luaRunner.includes("BJEscortFinishedPopupHide"));
check("lobby countdown event remains", luaRunner.includes("{ active = true, waiting = not choosingOwn, choosingOwn = choosingOwn }") &&
    luaRunner.includes("{ active = true, seconds = remaining }"));
check("HUD carries countdown and respawn", luaRunner.includes("countdownWaiting =") &&
    luaRunner.includes("countdownChoosingOwn =") && luaRunner.includes("respawnSecondsLeft = M.respawnSecondsLeft"));
for (const key of ["beamjoy.window.escortCountdown.chooseVehicle",
    "beamjoy.window.escortCountdown.waitingForVehicles", "beamjoy.window.escortCountdown.respawnIn",
    "beamjoy.race.go"]) {
    check("HUD uses " + key, html.includes("'" + key + "' | translate"));
    hasLocale(key);
}
check("GO is highlighted", html.includes(".hud-countdown strong.go") &&
    html.includes("$ctrl.countdownSecondsLeft === 0"));
check("finished result stays in HUD", html.includes("$ctrl.state === 'FINISHED'") &&
    html.includes("'beamjoy.window.main.tabs.escort.winner.'"));
console.log("PASS escort HUD UI (" + checks + " checks)");
