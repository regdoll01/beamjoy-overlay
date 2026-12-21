const fs = require("fs");
const path = require("path");
const vm = require("vm");
const root = path.join(__dirname, "..");
const read = (p) => fs.readFileSync(path.join(root, p), "utf8");
const source = read("BeamJoyClient/ui/modModules/beamjoy/windows/avalancheLeaderboard/app.js");
const html = read("BeamJoyClient/ui/modModules/beamjoy/windows/avalancheLeaderboard/app.html");
const host = read("BeamJoyClient/ui/modModules/beamjoy/windows/main/leaderboards/app.html");
const bridge = read("BeamJoyClient/lua/ge/extensions/beamjoy/avalanche.lua");
const locale = (name) => JSON.parse(read(`BeamJoyClient/beamjoy_locales/${name}.json`)
    .split(/\r?\n/).filter((line) => !/^\s*\/\//.test(line)).join("\n"));
const en = locale("en-US");
const ru = locale("ru_RU");
let component;
vm.runInNewContext(source, { angular: { module: () => ({ component: (_, value) => { component = value; } }) }, Date, Number, Array, Math });
const handlers = {}, scopeHandlers = {}, sends = [];
const rootScope = { $on: (name, callback) => { handlers[name] = callback; return () => { delete handlers[name]; }; } };
let watchTrack;
const scope = {
    $on: (name, callback) => { scopeHandlers[name] = callback; },
    $watch: (_, callback) => { watchTrack = callback; },
};
let tick;
const interval = (callback) => { tick = callback; return 1; };
let cancelled = false;
interval.cancel = () => { cancelled = true; };
const controller = {};
component.controller.call(controller, rootScope, scope, interval, () => (key) => key,
    { send: (name, args) => sends.push({ name, args }) });
const check = (label, ok) => { if (!ok) throw new Error(`FAIL ${label}`); console.log(`PASS ${label}`); };
controller.$onInit();
check("initial request", sends[0].name === "BJAvalancheLeaderboardRequest" && sends[0].args.join() === "1,finishes,");
watchTrack("", "");
check("initial watch does not duplicate request", sends.length === 1);
for (const rows of [{ foo: "bar" }, null, undefined]) {
    handlers.BJAvalancheLeaderboard({}, { page: 1, sort: "finishes", rows, availableTracks: [] });
    check("invalid rows ignored", controller.loading && controller.board === null);
}
handlers.BJAvalancheLeaderboard({}, { page: 1, sort: "finishes", rows: {}, availableTracks: {}, pages: 1 });
check("empty Lua tables end loading", !controller.loading && controller.board.rows.length === 0 && controller.tracks.length === 0);
controller.setSort("bestTime");
handlers.BJAvalancheLeaderboard({}, { page: 1, sort: "bestTime", rows: [], availableTracks: ["Bumps", "Straight Up"], pages: 2 });
check("catalog tracks received", controller.tracks.length === 2);
const drivers = [{ rank: 1, name: "First" }, { rank: 2, name: "Second" }];
handlers.BJAvalancheLeaderboard({}, { page: 1, sort: "bestTime", rows: drivers, availableTracks: undefined, pages: 2 });
check("array rows and missing tracks", controller.board.rows.length === 2 && controller.tracks.length === 2);
handlers.BJAvalancheLeaderboard({}, { page: 1, sort: "bestTime", rows: { "2": drivers[1], "1": drivers[0] }, availableTracks: { foo: "bar" }, pages: 2 });
check("numbered Lua rows ordered and tracks preserved", controller.board.rows[0].name === "First" &&
    controller.board.rows[1].name === "Second" && controller.tracks.length === 2);
controller.go(2);
check("page request", sends.at(-1).args[0] === 2);
controller.setSort("finishes");
check("sort resets page", controller.page === 1 && sends.at(-1).args[1] === "finishes");
controller.page = 2;
controller.board = { rows: [{ rank: 1 }] };
controller.trackId = "Bumps";
watchTrack("Bumps", "");
check("side filter resets page and board", controller.page === 1 && controller.board === null && controller.loading && sends.at(-1).args[2] === "Bumps");
handlers.BJAvalancheLeaderboard({}, { page: 1, sort: "finishes", trackId: "Straight Up", rows: [] });
check("stale filter ignored", controller.board === null);
handlers.BJAvalancheLeaderboard({}, { page: 1, sort: "finishes", trackId: "Bumps", rows: {}, availableTracks: {}, pages: 1 });
check("matching empty response accepted", controller.board?.trackId === "Bumps" && !controller.loading && controller.board.rows.length === 0);
controller.trackId = "";
watchTrack("", "Bumps");
check("all tracks selected from side", controller.page === 1 && controller.board === null && controller.loading && sends.at(-1).args[2] === "");
handlers.BJAvalancheLeaderboard({}, { page: 1, sort: "finishes", rows: drivers, availableTracks: { "1": "Bumps", "2": "Straight Up" }, pages: 1 });
check("numbered Lua tracks and array rows", !controller.loading && controller.board.rows.length === 2 && controller.tracks.join() === "Bumps,Straight Up");
check("time format", controller.timeLabel(62345) === "1:02.345");
check("right pane has no native filter", !html.includes("<select") && html.includes("!$ctrl.board.rows.length") && html.includes("$ctrl.go($ctrl.page+1)"));
check("left pane has track picks and binding", host.includes('class="lb-pick" ng-repeat="track in $ctrl.avalancheTracks') &&
    host.includes('ng-click="$ctrl.avalancheTrackId = track"') && host.includes('ng-click="$ctrl.avalancheTrackId = \'\'"') &&
    host.includes('track-id="$ctrl.avalancheTrackId" tracks="$ctrl.avalancheTracks"') &&
    host.includes('<span style="min-width: 0"><b>{{track}}</b></span>'));
check("bridge routes requests and responses", bridge.includes('send("avalancheLeaderboardRequest", page, sort, trackId)') && bridge.includes('send("BJAvalancheLeaderboard", data or {})'));
for (const key of Object.keys(en).filter((key) => key.startsWith("beamjoy.leaderboard.avalanche"))) {
    check(`paired locale ${key}`, typeof ru[key] === "string");
}
const count = sends.length;
handlers.BJUnload();
tick();
check("BJUnload gates retry", sends.length === count);
scopeHandlers.$destroy();
check("destroy clears subscriptions and interval", cancelled && !handlers.BJAvalancheLeaderboard && !handlers.BJUnload);
console.log("PASS Avalanche leaderboard UI");
