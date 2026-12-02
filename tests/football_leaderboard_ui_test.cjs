// Exercises the real Football leaderboard Angular controller without a game/CEF process.
const fs = require("fs");
const vm = require("vm");
const source = fs.readFileSync(require("path").join(__dirname,
    "..", "BeamJoyClient", "ui/modModules/beamjoy/windows/footballGoalsLeaderboard/app.js"), "utf8");
let component;
const angular = { module: () => ({ component: (_, value) => { component = value; } }) };
vm.runInNewContext(source, { angular, Date, Number, Array });
const handlers = {};
const rootScope = { $on: (name, callback) => { handlers[name] = callback; return () => {}; } };
const scopeHandlers = {};
const scope = { $on: (name, callback) => { scopeHandlers[name] = callback; } };
const sends = [];
const beamjoyStore = { send: (name, args) => sends.push({ name, args }) };
const interval = () => 1;
interval.cancel = () => {};
const filter = () => (key) => key;
const controller = {};
component.controller.call(controller, rootScope, scope, interval, filter, beamjoyStore);
controller.$onInit();
function check(label, value) {
    if (!value) throw new Error(`FAIL ${label}`);
    console.log(`PASS ${label}`);
}
check("initial request selects legacy goals ranking", sends[0].name === "BJFootballGoalsLeaderboardRequest" &&
    sends[0].args[0] === 1 && sends[0].args[1] === "goals");
controller.setSort("wins");
check("sort change resets pagination and requests selected sort", controller.page === 1 &&
    controller.sort === "wins" && sends.at(-1).args[1] === "wins");
controller.go(2);
check("page navigation preserves selected ranking", controller.page === 2 && sends.at(-1).args[0] === 2 &&
    sends.at(-1).args[1] === "wins");
handlers.BJFootballGoalsLeaderboard({}, { page: 2, sort: "goals", rows: [] });
check("stale ranking response is ignored", controller.board === null);
handlers.BJFootballGoalsLeaderboard({}, { page: 2, sort: "wins", rows: [], pages: 2 });
check("matching ranked page is accepted", controller.board && controller.board.sort === "wins");
controller.setSort("rate");
check("selecting winrate starts at first page", controller.page === 1 && controller.sort === "rate");
console.log("PASS Football leaderboard UI controller regressions");
