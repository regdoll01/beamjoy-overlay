const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

const dir = "BeamJoyClient/ui/modModules/beamjoy/windows/config/general/traffic/";
const markup = fs.readFileSync(dir + "app.html", "utf8");
assert.match(markup, /ng-model="\$ctrl\.data\.ghostMaxRealVehicles" min="1" max="25"/);
assert.match(markup, /title="[^"]+realVehiclesWarning/);
assert.match(markup, /ng-model="\$ctrl\.data\.ghostMaxGhosts" min="0" max="300"/);

let registered;
vm.runInNewContext(fs.readFileSync(dir + "app.js", "utf8"), {
    angular: { module: () => ({ component: (_, value) => { registered = value; } }) },
});
const sent = [];
const controller = {};
registered.controller.call(
    controller,
    { $on() {}, $watch() {} },
    { send: (...args) => sent.push(args) },
    { instant: (key) => key }
);
assert.equal(controller.data.backend, "native");
assert.equal(controller.data.ghostMaxGhosts, 120);
assert.equal(controller.data.ghostMaxRealVehicles, 10);
assert.deepEqual(Array.from(controller.backendOptions, (item) => item.value), ["native", "ghost"]);
controller.data.backend = "ghost";
controller.data.ghostMaxRealVehicles = "25";
controller.save();
assert.equal(sent[1][0], "BJTrafficSettings");
assert.equal(sent[1][1][0].backend, "ghost");
assert.equal(sent[1][1][0].ghostMaxRealVehicles, 25);
