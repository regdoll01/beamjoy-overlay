const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

const dir = "BeamJoyClient/ui/modModules/beamjoy/windows/config/general/traffic/";
const markup = fs.readFileSync(dir + "app.html", "utf8");
assert.match(markup, /ng-model="\$ctrl\.data\.ghostMaxRealVehicles" min="1" max="25"/);
assert.match(markup, /title="[^"]+realVehiclesWarning/);
assert.match(markup, /ng-model="\$ctrl\.data\.ghostMaxGhosts" min="0" max="300"/);
const modelSection = Array.from(markup.matchAll(/(<tbody[^>]*>)([\s\S]*?)<\/tbody>/g))
    .find(([, , body]) => body.includes("$ctrl.data.models"));
assert.ok(modelSection);
assert.equal(modelSection[1], "<tbody>");
assert.match(modelSection[2], /\$ctrl\.data\.weights\[model\]/);
assert.match(modelSection[2], /\$ctrl\.data\.smartSelection/);

let registered;
vm.runInNewContext(fs.readFileSync(dir + "app.js", "utf8"), {
    angular: {
        module: () => ({ component: (_, value) => { registered = value; } }),
        copy: structuredClone,
        equals: (a, b) => JSON.stringify(a) === JSON.stringify(b),
    },
});
const sent = [];
const controller = {};
let receiveSettings;
registered.controller.call(
    controller,
    { $on(name, callback) { receiveSettings = callback; }, $watch() {} },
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

const modelLabels = {
    simple_traffic: "Stock",
    agenty_traffic_fixture: "Custom traffic",
    "vehGroup:regional": "Regional group",
};
const stop = { stopPropagation() {} };
receiveSettings(null, { models: modelLabels, data: {
    ...controller.data, backend: "ghost", models: ["simple_traffic"], weights: { simple_traffic: 100 },
} });
assert.equal(controller.hideModels, false);
assert.equal(controller.showSmartSelection, true);
controller.data.smartSelection = true;
controller.save();
assert.equal(sent.at(-1)[1][0].smartSelection, true);
controller.selectedModel = "agenty_traffic_fixture";
controller.addModel(stop);
controller.selectedModel = "vehGroup:regional";
controller.addModel(stop);
controller.setRarity("agenty_traffic_fixture", 50);
controller.setRarity("vehGroup:regional", 10);
assert.equal(controller.showRarity, true);
assert.equal(controller.showSmartSelection, false);
controller.save();
const settings = sent.at(-1)[1][0];
assert.equal(settings.backend, "ghost");
assert.deepEqual(Array.from(settings.models), Object.keys(modelLabels));
assert.deepEqual({ ...settings.weights }, { simple_traffic: 100, agenty_traffic_fixture: 50, "vehGroup:regional": 10 });
assert.equal(settings.smartSelection, false);
