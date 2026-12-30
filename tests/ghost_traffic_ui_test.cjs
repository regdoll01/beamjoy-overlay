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
    ["ghostMaxGhosts", 0, 1000, 1, 1000],
    ["ghostGhostsPerPlayer", 0, 1000, 1, 38],
    ["ghostMaxRealVehicles", 1, 50, 1, 50],
    ["ghostRealPoolSize", 1, 100, 1, 100],
    ["ghostRealPerPlayer", 1, 50, 1, 7],
    ["ghostSpawnRadius", 200, 600, 1, 580],
    ["ghostPromoteDist", 45, 180, 1, 145],
    ["ghostMinDist", 0, 500, 1, 200],
    ["ghostAggression", 0.1, 1, 0.05, 0.65],
    ["ghostOvertake", 0, 1, 0.05, 0],
    ["ghostLampScale", 10, 300, 1, 80],
    ["ghostLampDist", 50, 500, 1, 275],
    ["ghostNightDensityPct", 50, 100, 5, 75],
    ["ghostCatalogCap", 8, 12, 1, 10],
];
for (const [key, min, max, step] of ranges) {
    const slider = ghostSection.match(new RegExp('<bj-slider ng-model="\\$ctrl\\.data\\.' + key + '"[^>]*>'))[0];
    for (const [attribute, value] of Object.entries({ min, max, "hard-min": min, "hard-max": max, step })) {
        assert.ok(slider.includes(` ${attribute}="${value}"`), `${key} ${attribute}`);
    }
}
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostAllowServices">/);
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostAutoDistribute">/);
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostGreenWave">/);
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostLaneOffset">/);
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostMainRoadPriority">/);
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostEmissiveLights">/);
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostBodyMotion">/);
assert.match(ghostSection, /<bj-toggle ng-model="\$ctrl\.data\.ghostPlayerReaction">/);
assert.doesNotMatch(markup, /ghostUseCustomPlates/);
assert.doesNotMatch(markup, /ghostUseExtendedPalette/);
assert.match(ghostSection, /<tr ng-hide="\$ctrl\.data\.ghostAutoDistribute">(?:(?!<\/tr>)[\s\S])*ghostGhostsPerPlayer/);
const hints = {
    toggle: "toggleHint",
    maxGhosts: "maxGhostsHint",
    autoDistribute: "autoDistributeHint",
    ghostsPerPlayer: "ghostsPerPlayerHint",
    maxRealVehicles: "realVehiclesWarning",
    realPoolSize: "realPoolSizeHint",
    realPerPlayer: "realPerPlayerHint",
    spawnRadius: "spawnRadiusHint",
    promoteDist: "promoteDistHint",
    minDist: "minDistHint",
    aggression: "aggressionHint",
    overtake: "overtakeHint",
    lampScale: "lampScaleHint",
    lampDist: "lampDistHint",
    allowServices: "allowServicesHint",
    greenWave: "greenWaveHint",
    laneOffset: "laneOffsetHint",
    mainRoadPriority: "mainRoadPriorityHint",
    emissiveLights: "emissiveLightsHint",
    bodyMotion: "bodyMotionHint",
    playerReaction: "playerReactionHint",
    nightDensityPct: "nightDensityPctHint",
    catalogCap: "catalogCapHint",
};
for (const [label, hint] of Object.entries(hints)) {
    const cell = markup.match(new RegExp(`<td[^>]*>\\{\\{"beamjoy\\.ghostTraffic\\.${label}"\\|translate\\}\\}</td>`))[0];
    assert.ok(cell.includes(`title="{{'beamjoy.ghostTraffic.${hint}'|translate}}"`), label);
}
for (const locale of ["ru_RU", "en-US"]) {
    const translations = fs.readFileSync(`BeamJoyClient/beamjoy_locales/${locale}.json`, "utf8");
    for (const [label, hint] of Object.entries(hints)) {
        assert.ok(translations.includes(`"beamjoy.ghostTraffic.${label}":`), label);
        assert.ok(translations.includes(`"beamjoy.ghostTraffic.${hint}":`), hint);
    }
}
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
const watchers = new Set();
const firstWatch = Symbol("first watch");
function digest() {
    for (let pass = 0; pass < 10; pass++) {
        let changed = false;
        for (const watch of watchers) {
            const value = watch.get();
            if (
                watch.last === firstWatch ||
                (watch.deep ? JSON.stringify(value) !== watch.last : value !== watch.last)
            ) {
                watch.last = watch.deep ? JSON.stringify(value) : value;
                watch.changed(value);
                changed = true;
            }
        }
        if (!changed) return;
    }
    assert.fail("Traffic settings digest did not settle");
}
registered.controller.call(
    controller,
    {
        $on(name, callback) {
            assert.equal(name, "BJTrafficSettings");
            receiveSettings = callback;
            return () => { receiveSettings = undefined; };
        },
        $watch(get, changed, deep = false) {
            const watch = { get, changed, deep, last: firstWatch };
            watchers.add(watch);
            return () => { watchers.delete(watch); };
        },
    },
    { send: (...args) => sent.push(structuredClone(args)) }
);
assert.equal(watchers.size, 2);
const [backendWatch, dataWatch] = watchers;
assert.equal(backendWatch.deep, false);
assert.equal(backendWatch.get(), controller.useGhost);
assert.equal(dataWatch.deep, true);
assert.equal(dataWatch.get(), controller.data);
digest();
assert.equal(controller.data.backend, "native");
assert.equal(controller.data.ghostMaxGhosts, 120);
assert.equal(controller.data.ghostMaxRealVehicles, 10);
assert.equal(controller.data.ghostRealPoolSize, 16);
assert.equal(controller.default.ghostAutoDistribute, false);
assert.equal(controller.default.ghostAllowServices, true);
assert.equal(controller.default.ghostGreenWave, true);
assert.equal(controller.default.ghostLaneOffset, true);
assert.equal(controller.default.ghostMainRoadPriority, true);
assert.equal(controller.default.ghostOvertake, 0.30);
assert.equal(controller.default.ghostPlayerReaction, false);
assert.equal(controller.default.ghostNightDensityPct, 100);
assert.equal(controller.default.ghostEmissiveLights, false);
assert.equal(controller.default.ghostBodyMotion, false);
assert.equal(controller.default.ghostCatalogCap, 8);
assert.equal(controller.default.ghostUseCustomPlates, undefined);
assert.equal(controller.default.ghostUseExtendedPalette, undefined);
controller.useGhost = true;
digest();
assert.equal(controller.data.backend, "ghost");
assert.equal(controller.dirty, false);
for (const [key, , , , value] of ranges) controller.data[key] = String(value);
controller.data.ghostAllowServices = 0;
controller.data.ghostAutoDistribute = 1;
controller.data.ghostGreenWave = 0;
controller.data.ghostLaneOffset = 0;
controller.data.ghostMainRoadPriority = 0;
controller.data.ghostEmissiveLights = 1;
controller.data.ghostBodyMotion = 1;
controller.data.ghostPlayerReaction = 1;
controller.save();
assert.equal(sent[1][0], "BJTrafficSettings");
assert.equal(sent[1][1][0].backend, "ghost");
for (const [key, , , , value] of ranges) assert.equal(sent[1][1][0][key], value, key);
assert.equal(sent[1][1][0].ghostAllowServices, false);
assert.equal(sent[1][1][0].ghostAutoDistribute, true);
assert.equal(sent[1][1][0].ghostGreenWave, false);
assert.equal(sent[1][1][0].ghostLaneOffset, false);
assert.equal(sent[1][1][0].ghostMainRoadPriority, false);
assert.equal(sent[1][1][0].ghostEmissiveLights, true);
assert.equal(sent[1][1][0].ghostBodyMotion, true);
assert.equal(sent[1][1][0].ghostPlayerReaction, true);
// Empty numeric field must not silently coerce to 0
controller.data.ghostCatalogCap = "";
controller.data.ghostNightDensityPct = "";
controller.save();
assert.equal(sent.at(-1)[1][0].ghostCatalogCap, 8);
assert.equal(sent.at(-1)[1][0].ghostNightDensityPct, 100);
controller.useGhost = false;
digest();
controller.data.ghostAutoDistribute = 0;
controller.save();
assert.equal(sent.at(-1)[1][0].backend, "native");
assert.equal(sent.at(-1)[1][0].ghostAggression, 0.65);
assert.equal(sent.at(-1)[1][0].ghostAutoDistribute, false);

const modelLabels = {
    simple_traffic: "Stock",
    agenty_traffic_fixture: "Custom traffic",
    "vehGroup:regional": "Regional group",
};
const stop = { stopPropagation() {} };
receiveSettings(null, { models: modelLabels, data: {
    ...controller.data, backend: "ghost", models: ["simple_traffic"], weights: { simple_traffic: 100 },
} });
digest();
assert.equal(controller.useGhost, true);
assert.equal(controller.dirty, false);
controller.data.ghostRealPoolSize = 40;
digest();
assert.equal(controller.dirty, true);
controller.cancel();
digest();
assert.equal(controller.data.ghostRealPoolSize, 100);
assert.equal(controller.dirty, false);
controller.useGhost = false;
digest();
assert.equal(controller.data.backend, "native");
assert.equal(controller.dirty, true);
controller.cancel();
digest();
assert.equal(controller.useGhost, true);
assert.equal(controller.data.backend, "ghost");
assert.equal(controller.dirty, false);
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

const limitedLabels = { simple_traffic: "Stock" };
const serverData = { ...settings, ghostRealPoolSize: 48 };
const writesBeforeOpen = sent.length;
receiveSettings(null, { models: limitedLabels, data: serverData });
digest();
assert.equal(sent.length, writesBeforeOpen);
assert.deepEqual(Array.from(controller.data.models), Object.keys(modelLabels));
assert.deepEqual(controller.data.models, serverData.models);
assert.deepEqual(controller.data.weights, serverData.weights);
assert.equal(controller.hideModels, false);
assert.equal(controller.modelOptions.length, 0);
assert.equal(controller.dirty, false);

controller.setRarity("vehGroup:regional", 25);
digest();
assert.equal(controller.dirty, true);
controller.cancel();
digest();
assert.deepEqual(controller.data.weights, serverData.weights);
assert.equal(controller.dirty, false);

controller.removeModel(stop, "agenty_traffic_fixture");
controller.data.ghostRealPoolSize = "40";
digest();
assert.equal(controller.dirty, true);
const refreshedData = { ...serverData, ghostRealPoolSize: 46 };
receiveSettings(null, { models: limitedLabels, data: refreshedData });
assert.equal(sent.length, writesBeforeOpen);
assert.equal(controller.dirty, true);
assert.equal(controller.data.ghostRealPoolSize, "40");
assert.deepEqual(Array.from(controller.data.models), ["simple_traffic", "vehGroup:regional"]);
controller.cancel();
digest();
assert.equal(sent.length, writesBeforeOpen);
assert.equal(controller.dirty, false);
assert.equal(controller.data.ghostRealPoolSize, 46);
assert.deepEqual(controller.data.models, refreshedData.models);
assert.deepEqual(controller.data.weights, refreshedData.weights);

controller.removeModel(stop, "agenty_traffic_fixture");
controller.data.ghostRealPoolSize = "40";
controller.save();
assert.equal(sent.length, writesBeforeOpen + 1);
assert.equal(sent.at(-1)[0], "BJTrafficSettings");
const saved = sent.at(-1)[1][0];
assert.deepEqual(saved.models, ["simple_traffic", "vehGroup:regional"]);
assert.deepEqual(saved.weights, { simple_traffic: 100, "vehGroup:regional": 10 });
assert.equal(saved.ghostRealPoolSize, 40);

receiveSettings(null, { models: limitedLabels, data: { ...saved, models: [], weights: {} } });
assert.equal(sent.length, writesBeforeOpen + 1);
assert.deepEqual(Array.from(controller.data.models), ["simple_traffic"]);
assert.equal(controller.modelOptions.length, 0);
assert.equal(controller.hideRemoveModel, true);
controller.cancel();
assert.deepEqual(Array.from(controller.data.models), ["simple_traffic"]);
assert.equal(sent.length, writesBeforeOpen + 1);
controller.$onDestroy();
assert.equal(receiveSettings, undefined);
assert.equal(watchers.size, 0);
