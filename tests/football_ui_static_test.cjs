// Static regression checks for Football UI source (no browser runtime, not a game test).
// Run: node tests/football_ui_static_test.cjs
const fs = require("fs");
const path = require("path");
const root = path.resolve(__dirname, "..", "BeamJoyClient");
const read = (p) => fs.readFileSync(path.join(root, p), "utf8");
let passed = 0;
let failed = 0;
function check(name, cond, detail) {
    if (cond) { passed++; console.log("PASS  " + name); }
    else { failed++; console.log("FAIL  " + name + (detail ? "  -> " + detail : "")); }
}
const fgl = read("ui/modModules/beamjoy/windows/footballGoalsLeaderboard/app.html");
const lb = read("ui/modModules/beamjoy/windows/main/leaderboards/app.html");
const act = read("ui/modModules/beamjoy/windows/main/football/app.html");
const cfg = read("ui/modModules/beamjoy/windows/config/footballArena/app.html");
const cfgJs = read("ui/modModules/beamjoy/windows/config/footballArena/app.js");
const en = JSON.parse(read("beamjoy_locales/en-US.json").split(/\r?\n/).filter((l) => !/^\s*\/\//.test(l)).join("\n"));
const ru = JSON.parse(read("beamjoy_locales/ru_RU.json").split(/\r?\n/).filter((l) => !/^\s*\/\//.test(l)).join("\n"));

check("leaderboard chip uses the shared drivers key", /leaderboard\.drivers/.test(fgl));
check("leaderboard no longer renders the all-time chip", !/leaderboard\.football\.allTime/.test(fgl));
check("sidebar no longer renders the all-time line", !/leaderboard\.football\.allTime/.test(lb));
check("leaderboard keeps the Driver column", /leaderboard\.col\.driver/.test(fgl));
check("leaderboard uses the Derby board classes", /dlb-grid lbx-head football/.test(fgl) && /dlb-grid lbx-row football/.test(fgl));
check("leaderboard keeps scoreGoals column", /leaderboard\.football\.goals/.test(fgl));
check("leaderboard exposes four native sort choices", ["goals", "wins", "games", "rate"].every((s) =>
    fgl.includes(`setSort('${s}')`) && fgl.includes(`sort === '${s}'`)));
check("legacy rows without match history display an em dash", /row\.rate === null[\s\S]*—/.test(fgl));
check("football stats labels are paired in EN/RU", ["wins", "games", "rate"].every((k) =>
    !!en[`beamjoy.leaderboard.football.${k}`] && !!ru[`beamjoy.leaderboard.football.${k}`]));
check("leaderboard has a native empty state", /lbx-empty/.test(fgl));
check("leaderboard pager uses the native segmented control", /fgl-pager[\s\S]*lbx-seg/.test(fgl));
check("no literal 'players' football counter left", !/\{\{\$ctrl\.board\.players\}\}\s*\{\{'beamjoy\.leaderboard\.football\.players'/.test(fgl));
check("drivers locale present in both locales", !!en["beamjoy.leaderboard.drivers"] && !!ru["beamjoy.leaderboard.drivers"]);
check("EN drivers label is a count", /\{n\} drivers/.test(en["beamjoy.leaderboard.drivers"]));

check("activities arena rows use the Races card layout", /class="bjr-card fball-card"/.test(act) && /class="top"/.test(act) && /class="info"/.test(act));
check("arena name and spawn metadata are inside .info", /class="name">\{\{arena\.name\}\}/.test(act) && /teamSpawns[\s\S]*team1SpawnCount/.test(act));
check("Create match button sits in the row action slot", /class="bjr-btn primary"[\s\S]*football\.start/.test(act));
check("disabled arena keeps a chip", /bjr-chip" ng-if="!arena\.enabled"/.test(act));
check("editor button is retained", /canEditArena\(\)/.test(act));
check("long-name wrapping rule exists", /\.fball-card \.info[\s\S]*min-width: 0[\s\S]*overflow-wrap/.test(act));
check("old d-flex arena row removed", !/bjr-card session-row d-flex/.test(act));

check("config no longer has the Ball accordion", !/football-arena-ball/.test(cfg));
check("config no longer has a ball model selector", !/meta\.ballModel/.test(cfg) && !/ballModelOptions/.test(cfg));
check("config no longer has a ball config selector", !/meta\.ballConfig/.test(cfg) && !/ballConfigOptions/.test(cfg));
check("config keeps the ball spawn point editor", /key: "ballSpawn"/.test(cfgJs));
check("config keeps goal and boundary editors", /key: "goal1"/.test(cfgJs) && /activeSection === 'boundary'/.test(cfg));
check("config JS no longer sends ball setters", !/SetBallModel|SetBallConfig/.test(cfgJs));

const actJs = read("ui/modModules/beamjoy/windows/main/football/app.js");
check("create-match options expose goalCollision toggle next to joinInProgress",
    /startOptions\.allowJoinInProgress[\s\S]{0,300}bj-toggle ng-model="\$ctrl\.startOptions\.goalCollision"/.test(act));
check("goalCollision default comes from arena defaults and stays false", /goalCollision: d\.goalCollision === true/.test(actJs));
check("goalCollision label and hint exist in EN and RU", ["goalCollision", "goalCollisionHint"].every((k) =>
    !!en[`beamjoy.window.main.tabs.football.settings.${k}`] && !!ru[`beamjoy.window.main.tabs.football.settings.${k}`]));
check("goalCollision RU label is translated", /[А-Яа-я]/.test(ru["beamjoy.window.main.tabs.football.settings.goalCollision"]));
check("arena editor places goalCollision beside joinInProgress",
    /meta\.defaults\.allowJoinInProgress[\s\S]{0,400}meta\.defaults\.goalCollision/.test(cfg));
check("arena editor sends goalCollision toggle changes",
    /\$watch\(\(\) => this\.meta\.defaults && this\.meta\.defaults\.goalCollision[\s\S]*this\.send\("BJEditorFootballArenaSetDefaults", this\.meta\.defaults\)/.test(cfgJs));
check("arena goalCollision label exists in EN and RU", !!en["beamjoy.window.config.tabs.footballArena.defaults.goalCollision"]
    && !!ru["beamjoy.window.config.tabs.footballArena.defaults.goalCollision"]);
check("arena editor defaults normalize goalCollision", /goalCollision = raw\.goalCollision == true/.test(
    read("lua/ge/extensions/beamjoy/ui/footballEditor.lua")));

// Arena availability / blocked start / preserved joinable lobby entry checks.
const vm = require("vm");
const serverRoot = path.resolve(__dirname, "..", "BeamJoyServer");
const srvEn = JSON.parse(fs.readFileSync(path.join(serverRoot, "locales/en-US.json"), "utf8"));
const srvRu = JSON.parse(fs.readFileSync(path.join(serverRoot, "locales/ru_RU.json"), "utf8"));
const fbBridge = read("lua/ge/extensions/beamjoy/football.lua");
const reasonKeys = ["occupied", "draining", "overlap", "unknownBounds"];
check("all four Football arenaUnavailable reasons exist in client EN and RU",
    reasonKeys.every((r) => !!en[`beamjoy.window.main.tabs.football.arenaUnavailable.${r}`]
        && /[А-Яа-я]/.test(ru[`beamjoy.window.main.tabs.football.arenaUnavailable.${r}`])));
const serverReasonKeys = ["arenaOccupied", "arenaDraining", "arenaOverlap", "arenaUnknownBounds"];
check("all four Football server error keys exist in server EN and RU",
    serverReasonKeys.every((k) => !!srvEn[`football.error.${k}`]
        && /[А-Яа-я]/.test(srvRu[`football.error.${k}`])));
check("template disables Start button via canStartArena and shows localized reason",
    /ng-disabled="!\$ctrl\.canStartArena\(arena\)"/.test(act)
    && /football\.arenaUnavailable\.' \+ \$ctrl\.arenaUnavailableReason\(arena\)/.test(act));
check("open lobby Join button stays separate on session.joinable",
    /ng-if="session\.joinable" ng-click="\$ctrl\.joinSession\(\$event, session\)"/.test(act)
    && !/joinSession[\s\S]{0,80}canStartArena/.test(act));
check("client bridge forwards arenaAvailability as BJFootballArenaAvailability",
    fbBridge.includes("onSessionsList(list, availability)")
    && fbBridge.includes("normalizeArenaAvailability")
    && fbBridge.includes('"BJFootballArenaAvailability"'));
check("Russian Football wording avoids ambiguous phrasing",
    srvRu["football.error.arenaOverlap"].includes("другой зарезервированной площадкой")
    && srvRu["football.error.arenaUnknownBounds"].includes("одновременно с другой сессией")
    && ru["beamjoy.window.main.tabs.football.arenaUnavailable.unknownBounds"].includes("одновременно с другой сессией"));

let fbComponent;
vm.runInNewContext(actJs, {
    angular: { module: () => ({ component: (_, value) => { fbComponent = value; } }) },
    Map, Array, String, Number, Math, Object,
});
const fbHandlers = {}, fbSends = [];
const fbCtrl = {};
fbComponent.controller.call(
    fbCtrl,
    { $on: (n, cb) => { fbHandlers[n] = cb; return () => {}; }, $broadcast: () => {} },
    { $on: () => {} },
    () => (k) => en[k] || k,
    { players: { self: { playerID: 1 } }, permissions: { hasAllPermissions: () => false },
        send: (name, args) => fbSends.push({ name, args }) },
    { latest: () => null },
    {}
);
fbHandlers.BJFootballArenaInfo({}, {
    arenas: [
        { id: 1, name: "Derby", enabled: true },
        { id: 2, name: "Parking", enabled: true },
        { id: 3, name: "Custom", enabled: true },
    ],
});
// Sequential IDs (1, 2) delivered as a 0-based JS array (matching CEF serialization).
fbHandlers.BJFootballArenaAvailability({}, [
    { arenaId: 1, available: false, reason: "occupied" },
    { arenaId: 2, available: true },
]);
check("sequential array keeps arena 1 blocked and arena 2 free without off-by-one shift",
    !fbCtrl.canStartArena({ id: 1, enabled: true }) && fbCtrl.arenaUnavailableReason({ id: 1 }) === "occupied"
    && fbCtrl.canStartArena({ id: 2, enabled: true }) && fbCtrl.arenaUnavailableReason({ id: 2 }) === null);
// Sparse IDs (1, 5) delivered as a 0-based JS array.
fbHandlers.BJFootballArenaAvailability({}, [
    { arenaId: 1, available: false, reason: "occupied" },
    { arenaId: 5, available: true },
]);
check("sparse array keeps arena 1 blocked and arena 5 free",
    !fbCtrl.canStartArena({ id: 1, enabled: true }) && fbCtrl.arenaUnavailableReason({ id: 1 }) === "occupied"
    && fbCtrl.canStartArena({ id: 5, enabled: true }) && fbCtrl.arenaUnavailableReason({ id: 5 }) === null);
fbHandlers.BJFootballArenaAvailability({}, [
    { arenaId: 1, available: false, reason: "occupied" },
    { arenaId: 2, available: true },
    { arenaId: 3, available: false, reason: "unknownBounds" },
]);
check("controller blocks occupied and unknownBounds arenas while keeping free arena startable",
    !fbCtrl.canStartArena({ id: 1, enabled: true }) && fbCtrl.arenaUnavailableReason({ id: 1 }) === "occupied"
    && fbCtrl.canStartArena({ id: 2, enabled: true }) && fbCtrl.arenaUnavailableReason({ id: 2 }) === null
    && !fbCtrl.canStartArena({ id: 3, enabled: true }) && fbCtrl.arenaUnavailableReason({ id: 3 }) === "unknownBounds");
fbCtrl.start({ stopPropagation() {} }, { id: 1, enabled: true });
check("start() does not open settings for an occupied arena", fbCtrl.startingArena == null);
fbCtrl.start({ stopPropagation() {} }, { id: 2, enabled: true });
check("start() opens settings for a free arena", fbCtrl.startingArena && fbCtrl.startingArena.id === 2);
fbHandlers.BJFootballArenaAvailability({}, [
    { arenaId: 2, available: false, reason: "draining" },
]);
fbCtrl.confirmStart({ stopPropagation() {} });
check("confirmStart() cancels cleanly if arena becomes draining before submit",
    fbSends.length === 0 && fbCtrl.startingArena === null);
fbCtrl.joinSession({ stopPropagation() {} }, { id: "s-open", joinable: true });
check("joinSession() remains usable even when arenas are unavailable",
    fbSends.length === 1 && fbSends[0].name === "BJFootballJoin" && fbSends[0].args[0] === "s-open");

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed === 0 ? 0 : 1);
