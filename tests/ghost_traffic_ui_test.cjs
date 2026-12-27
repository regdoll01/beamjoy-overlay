const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

const dir = "BeamJoyClient/ui/modModules/beamjoy/windows/config/general/traffic/";
const markup = fs.readFileSync(dir + "app.html", "utf8");
assert.doesNotMatch(markup, /<bj-select[^>]+ng-model="\$ctrl\.data\.backend"/);
assert.match(markup, /<bj-toggle ng-model="\$ctrl\.useGhost">/);
assert.match(markup, /<tbody ng-show="!\$ctrl\.useGhost">/);
const ghostSection = markup.match(/<tbody ng-show="\$ctrl\.useGhost">([\s\S]*?)<\/tbody>/)[1];
const ranges = [
    ["ghostMaxGhosts", 0, 300, 1, 299],
    ["ghostGhostsPerPlayer", 0, 300, 1, 38],
    ["ghostMaxRealVehicles", 1, 25, 1, 25],
    ["ghostRealPerPlayer", 1, 25, 1, 7],
    ["ghostSpawnRadius", 200, 600, 1, 580],
    ["ghostPromoteDist", 45, 180, 1, 145],
    ["ghostMinDist", 0, 500, 1, 200],
    ["ghostAggression", 0.1, 1, 0.05, 0.65],
    ["ghostOvertake", 0, 1, 0.05, 0],
    ["ghostLampScale", 10, 300, 1, 80],
    ["ghostLampDist", 50, 500, 1, 275],
];
for (const [key, min, max, step] of ranges) {
    const slider = ghostSection.match(new RegExp('<bj-slider ng-model="\\$ctrl\\.data\\.' + key + '"[^>]*>'))[0];
    for (const [attribute, value] of Object.entries({ min, max, step })) {
        assert.ok(slider.includes(` ${attribute}="${value}"`), `${key} ${attribute}`);
    }
}
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostAllowServices">/);
assert.match(ghostSection, /title="[^"]+realVehiclesWarning/);
assert.match(ghostSection, /title="[^"]+overtakeHint/);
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
const watchers = [];
registered.controller.call(
    controller,
    {
        $on(name, callback) {
            assert.equal(name, "BJTrafficSettings");
            receiveSettings = callback;
            return () => { receiveSettings = undefined; };
        },
        $watch(get, changed) {
            watchers.push(() => changed(get()));
            return () => { watchers.pop(); };
        },
    },
    { send: (...args) => sent.push(structuredClone(args)) }
);
assert.equal(controller.data.backend, "native");
assert.equal(controller.data.ghostMaxGhosts, 120);
assert.equal(controller.data.ghostMaxRealVehicles, 10);
assert.equal(controller.default.ghostAllowServices, true);
controller.useGhost = true;
watchers.forEach((watch) => watch());
assert.equal(controller.data.backend, "ghost");
for (const [key, , , , value] of ranges) controller.data[key] = String(value);
controller.data.ghostAllowServices = 0;
controller.save();
assert.equal(sent[1][0], "BJTrafficSettings");
assert.equal(sent[1][1][0].backend, "ghost");
for (const [key, , , , value] of ranges) assert.equal(sent[1][1][0][key], value, key);
assert.equal(sent[1][1][0].ghostAllowServices, false);
controller.useGhost = false;
watchers.forEach((watch) => watch());
controller.save();
assert.equal(sent.at(-1)[1][0].backend, "native");
assert.equal(sent.at(-1)[1][0].ghostAggression, 0.65);

const modelLabels = {
    simple_traffic: "Stock",
    agenty_traffic_fixture: "Custom traffic",
    "vehGroup:regional": "Regional group",
};
const stop = { stopPropagation() {} };
receiveSettings(null, { models: modelLabels, data: {
    ...controller.data, backend: "ghost", models: ["simple_traffic"], weights: { simple_traffic: 100 },
} });
assert.equal(controller.useGhost, true);
controller.useGhost = false;
watchers.forEach((watch) => watch());
controller.cancel();
assert.equal(controller.useGhost, true);
assert.equal(controller.data.backend, "ghost");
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
controller.$onDestroy();
assert.equal(receiveSettings, undefined);
assert.equal(watchers.length, 0);
