const fs = require("fs");
const path = require("path");
const vm = require("vm");
const root = path.join(__dirname, "..");
const read = (p) => fs.readFileSync(path.join(root, p), "utf8");
const source = read("BeamJoyClient/ui/modModules/beamjoy/windows/main/avalanche/app.js");
const html = read("BeamJoyClient/ui/modModules/beamjoy/windows/main/avalanche/app.html");
const bridge = read("BeamJoyClient/lua/ge/extensions/beamjoy/avalanche.lua");
const locale = (name) => JSON.parse(read(`BeamJoyClient/beamjoy_locales/${name}.json`)
    .split(/\r?\n/).filter((line) => !/^\s*\/\//.test(line)).join("\n"));
const en = locale("en-US");
const ru = locale("ru_RU");
const check = (label, ok) => { if (!ok) throw new Error(`FAIL ${label}`); console.log(`PASS ${label}`); };

let component;
vm.runInNewContext(source, {
    angular: { module: () => ({ component: (_, value) => { component = value; } }) },
    Object, Array, Number, Math, Infinity, Date,
});
const handlers = {}, sends = [];
const rootScope = { $on: (name, cb) => { handlers[name] = cb; return () => {}; } };
const controller = {};
component.controller.call(controller, rootScope, { $on: () => {} }, { players: { self: { playerID: 1 } },
    send: (name, args) => sends.push({ name, args }) }, () => (key) => key);

const entry = (model, config, verified) => ({ model, config, enabled: true, massKg: 100, verifiedTracks: verified });
const snapshot = (extra = {}) => ({
    active: false, phase: "INACTIVE", map: "west_coast_usa", settings: { enabled: true },
    availableTracks: [{ id: "Bumps", maxParticipants: 4 }, { id: "Straight Up", maxParticipants: 4 }, { id: "Barren", maxParticipants: 2 }],
    propCatalog: [
        entry("rocks", "rock7", { Bumps: true, "Straight Up": true }),
        entry("steel_coil", "2ton_brass", { Bumps: true, "Straight Up": true }),
        entry("rocks", "rock2", { Bumps: false, "Straight Up": true }),
    ],
    difficulties: {
        hard: { poolSize: 12, intervalMin: 1, intervalMax: 2, intervalSeconds: 1.5,
            props: [{ model: "rocks", config: "rock7" }, { model: "rocks", config: "rock2" }] },
        easy: { poolSize: 4, intervalMin: 4, intervalMax: 6, intervalSeconds: 5,
            props: [{ model: "rocks", config: "rock7" }, { model: "steel_coil", config: "2ton_brass" }] },
        medium: { poolSize: 8, intervalMin: 2, intervalMax: 4, intervalSeconds: 3,
            props: [{ model: "rocks", config: "rock7" }, { model: "steel_coil", config: "2ton_brass" }] },
    },
    poolSizeMin: 1, poolSizeMax: 12, intervalMin: 1, intervalMax: 30,
    createAvailability: { freeCapacity: 10 },
    ...extra,
});

handlers.BJAvalancheState({}, snapshot());
check("first track is preselected", controller.createTrackId === "Bumps");
check("difficulty list comes from the snapshot, easy -> medium -> hard",
    controller.difficultyList().join() === "easy,medium,hard");
check("medium preset auto-fills size and interval",
    controller.createDifficulty === "medium" && controller.createPoolSize === 8 && controller.createInterval === 3);
check("bounds come from the snapshot", controller.poolSizeBounds().min === 1 && controller.poolSizeBounds().max === 12);
check("interval slider is limited by the selected preset",
    controller.intervalBounds().min === 2 && controller.intervalBounds().max === 4);
check("track card prop count reflects the verified pool", controller.trackPropCount({ id: "Bumps" }) === 2
    && controller.trackPropCount({ id: "Barren" }) === 0);

controller.selectCreateDifficulty("easy");
check("easy preset auto-fills", controller.createPoolSize === 4 && controller.createInterval === 5
    && controller.intervalBounds().min === 4 && controller.intervalBounds().max === 6);
controller.selectCreateDifficulty("hard");
check("hard preset auto-fills", controller.createPoolSize === 12 && controller.createInterval === 1.5);
controller.selectCreateTrack("Bumps");
check("hard pool preview excludes configs unverified for the track",
    controller.createProps().map((p) => p.config).join() === "rock7");
check("hard preset is rejected by capacity (12 > 10 free)",
    controller.createProblem() === "native_vehicle_capacity" && !controller.canCreate());
controller.createPoolSize = 10;
check("pool size within capacity re-enables create", controller.createProblem() === null && controller.canCreate());
controller.createPoolSize = 13;
check("pool size above the snapshot bound is invalid", controller.createProblem() === "invalid_pool_settings");
controller.createPoolSize = 10;
controller.createInterval = 5;
check("interval above the preset bound is invalid", controller.createProblem() === "invalid_pool_settings");
controller.createInterval = 1.5;
controller.selectCreateTrack("Barren");
check("track without verified props blocks create", controller.createProblem() === "prop_catalog_unavailable");
controller.selectCreateTrack("Bumps");

handlers.BJAvalancheState({}, snapshot({ createAvailability: { reason: "native_capacity_unavailable" } }));
check("unavailable MaxCars blocks create and keeps the user's choice",
    controller.createDifficulty === "hard" && controller.createProblem() === "native_capacity_unavailable");
handlers.BJAvalancheState({}, snapshot());
check("refresh keeps the selected track and difficulty", controller.createTrackId === "Bumps"
    && controller.createDifficulty === "hard" && controller.createPoolSize === 10);

controller.create();
check("BJAvalancheCreate sends track and options", sends.length === 1 && sends[0].name === "BJAvalancheCreate"
    && sends[0].args[0] === "Bumps" && sends[0].args[1].difficulty === "hard"
    && sends[0].args[1].poolSize === 10 && sends[0].args[1].releaseInterval === 1.5);
controller.createPoolSize = 99;
controller.create();
check("invalid form sends nothing", sends.length === 1);

check("template uses full-width create button and the preview", html.includes("avalanche-create")
    && html.includes("$ctrl.createProps()") && html.includes("$ctrl.poolSizeBounds()"));
check("create form uses shared bj-slider for pool size and interval",
    /<bj-slider ng-model="\$ctrl\.createPoolSize"/.test(html) && /<bj-slider ng-model="\$ctrl\.createInterval"/.test(html)
    && !html.includes('type="range"') && !/ng-model="\$ctrl\.create(PoolSize|Interval)"[^>]*>\s*<\/?input/.test(html)
    && !/<input[^>]*ng-model="\$ctrl\.create(PoolSize|Interval)"/.test(html));
const sliderTags = [...html.matchAll(/<bj-slider\b[\s\S]*?>/g)].map((m) => m[0]);
const poolSlider = sliderTags.find((tag) => tag.includes('ng-model="$ctrl.createPoolSize"')) || "";
const intervalSlider = sliderTags.find((tag) => tag.includes('ng-model="$ctrl.createInterval"')) || "";
check("bj-slider <? bindings use bare Angular expressions without {{...}}",
    poolSlider.includes('min="$ctrl.poolSizeBounds().min"')
    && poolSlider.includes('max="$ctrl.poolSizeBounds().max"')
    && poolSlider.includes('hard-max="$ctrl.poolSizeBounds().max"')
    && intervalSlider.includes('min="$ctrl.intervalBounds().min"')
    && intervalSlider.includes('max="$ctrl.intervalBounds().max"')
    && intervalSlider.includes('hard-max="$ctrl.intervalBounds().max"')
    && !/\{\{|\}\}/.test(poolSlider)
    && !/\{\{|\}\}/.test(intervalSlider));
// Previous round cleanup still pending on the server: Create must be disabled and guarded.
handlers.BJAvalancheState({}, snapshot({ awaitingCleanup: true, cleanupTicket: "t1" }));
check("awaitingCleanup disables create and reports the server reason",
    !controller.canCreate() && controller.createProblem() === "prop_cleanup_pending");
check("template disables the Create button through canCreate", /ng-disabled="!\$ctrl\.canCreate\(\)"/.test(html));
const beforeBlocked = sends.length;
controller.create();
check("awaitingCleanup blocks create()", sends.length === beforeBlocked);
handlers.BJAvalancheState({}, snapshot({ awaitingCleanup: false, cleanupPending: true }));
controller.createPoolSize = 10;
check("cleanupPending alone disables create", !controller.canCreate());
handlers.BJAvalancheState({}, snapshot({ awaitingCleanup: false, cleanupPending: false, settings: { enabled: false } }));
check("disabled avalanche settings blocks create", !controller.canCreate());
handlers.BJAvalancheState({}, snapshot({ awaitingCleanup: false, cleanupPending: false }));
controller.createPoolSize = 10;
check("cleanup finished snapshot re-enables create with the selection kept",
    controller.canCreate() && controller.createTrackId === "Bumps" && controller.createDifficulty === "hard");
handlers.BJAvalancheState({}, snapshot({ availableTracks: [] }));
check("empty availableTracks clears track selection and blocks create",
    controller.createTrackId === null && !controller.canCreate() && controller.createProblem() === "prop_catalog_unavailable");
handlers.BJAvalancheState({}, snapshot({ difficulties: {} }));
check("empty difficulties clears difficulty selection and blocks create",
    controller.createDifficulty === null && controller.difficultyList().length === 0 && !controller.canCreate());
handlers.BJAvalancheState({}, snapshot({
    active: true, phase: "LOBBY", trackId: "Bumps",
    difficulty: "medium", poolSize: 8, releaseInterval: 3,
}));
check("LOBBY state keeps host editing helpers intact",
    typeof controller.setDifficulty === "function" && typeof controller.savePool === "function"
    && controller.selectedTrack === "Bumps" && controller.difficulty === "medium"
    && controller.poolSize === 8 && controller.releaseInterval === 3);
handlers.BJAvalancheState({}, snapshot({ availableTracks: [{ id: "Straight Up", maxParticipants: 4 }] }));
check("vanished track resets selection to the first available", controller.createTrackId === "Straight Up");
handlers.BJAvalancheState({}, snapshot({ difficulties: { easy: snapshot().difficulties.easy } }));
check("vanished difficulty resets to the available preset and its defaults",
    controller.createDifficulty === "easy" && controller.createPoolSize === 4 && controller.createInterval === 5);

check("bridge forwards options only when provided", bridge.includes('send("avalancheCreate", id, opts)')
    && bridge.includes('send("avalancheCreate", id)'));
const used = new Set([...html.matchAll(/'(beamjoy\.window\.main\.tabs\.avalanche\.[A-Za-z.]*[A-Za-z])'/g)].map((m) => m[1]));
for (const key of used) check(`html key present in both locales ${key}`, typeof en[key] === "string" && typeof ru[key] === "string");
const keys = (table) => Object.keys(table).filter((k) => k.startsWith("beamjoy.window.main.tabs.avalanche.")).sort();
check("avalanche locale parity", JSON.stringify(keys(en)) === JSON.stringify(keys(ru)));
console.log("PASS Avalanche create UI");
