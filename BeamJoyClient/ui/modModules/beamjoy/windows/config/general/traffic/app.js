angular.module("beamjoy").component("bjConfigGeneralTraffic", {
    templateUrl:
        "/ui/modModules/beamjoy/windows/config/general/traffic/app.html",
    controller: function ($rootScope, beamjoyStore) {
        this.init = false;
        this.dirty = false;
        this.useGhost = false;
        const ghostDefaults = {
            backend: "native",
            ghostMaxGhosts: 120,
            ghostAutoDistribute: false,
            ghostGhostsPerPlayer: 120,
            ghostMaxRealVehicles: 10,
            ghostRealPoolSize: 16,
            ghostRealPerPlayer: 10,
            ghostSpawnRadius: 340,
            ghostPromoteDist: 95,
            ghostMinDist: 0,
            ghostAggression: 0.30,
            ghostOvertake: 0.30,
            ghostLampScale: 25,
            ghostLampDist: 100,
            ghostAllowServices: true,
        };
        this.data = {
            ...ghostDefaults,
            enabled: false,
            amount: 0,
            maxPerPlayer: 0,
            models: ["simple_traffic"],
            weights: {},
            smartSelection: false,
            parkedAmount: 0,
            parkedMaxPerPlayer: 0,
            plateFrontUsage: "normal",
            plateShape: "eu",
            plateDesign: "",
        };
        this.modelLabels = {};
        this.selectedModel = null;
        this.modelOptions = [{ value: "simple_traffic", label: "Traffic" }];
        this.hideModels = true;
        this.hideRemoveModel = false;
        this.showSmartSelection = false;
        this.showRarity = false;
        this.default = angular.copy(this.data);
        const updateBackend = () => {
            this.data.backend = this.useGhost ? "ghost" : "native";
        };

        this.plateFrontUsageOptions = [
            { value: "normal", label: "Normal" },
            { value: "none", label: "No Front Plates" },
            { value: "random", label: "Random" },
        ];
        this.plateShapeOptions = [
            { value: "eu", label: "EU (wide)" },
            { value: "us", label: "US (square)" },
        ];
        this.plateDesignOptions = [{ value: "", label: "Map Default" }];

        const updateDirty = () => {
            this.dirty = !angular.equals(this.data, this.default);
        };
        // Rarity only means anything once there's more than one source to weigh against each
        // other; also drops any leftover weight entry for a model that's no longer selected, so
        // dirty-checking doesn't get fooled by stale keys nobody can see or edit anymore.
        const updateWeights = () => {
            this.showRarity = this.data.models.length > 1;
            Object.keys(this.data.weights).forEach((k) => {
                if (!this.data.models.includes(k)) delete this.data.weights[k];
            });
            this.data.models.forEach((m) => {
                if (typeof this.data.weights[m] !== "number")
                    this.data.weights[m] = 100;
            });
        };
        // Population/region-weighted picking (native's own "Smart Selection" traffic setting)
        // only makes sense when every candidate config actually carries that metadata, which is
        // only guaranteed for stock simple_traffic, not vehGroups or other custom models.
        const updateShowSmartSelection = () => {
            this.showSmartSelection =
                this.data.models.length === 1 &&
                this.data.models[0] === "simple_traffic";
            if (!this.showSmartSelection) this.data.smartSelection = false;
        };
        const updateModelOptions = () => {
            this.modelOptions = Object.entries(this.modelLabels)
                .filter(([k, v]) => !this.data.models.includes(k))
                .map(([k, v]) => ({ value: k, label: v }))
                .sort((a, b) => a.label.localeCompare(b.label));
            if (
                this.modelOptions[0] &&
                !this.modelOptions.some((o) => o.value === this.selectedModel)
            ) {
                // set selected model if invalid
                this.selectedModel = this.modelOptions[0].value;
            } else if (
                this.selectedModel &&
                (this.modelOptions.length === 0 ||
                    !this.modelOptions.some(
                        (o) => o.value === this.selectedModel
                    ))
            ) {
                this.selectedModel = null;
            }
            if (this.data.models.length === 0) {
                this.data.models.push("simple_traffic");
                this.hideRemoveModel = true;
            } else {
                this.hideRemoveModel =
                    this.data.models.length === 1 &&
                    this.data.models[0] === "simple_traffic";
            }
        };
        beamjoyStore.send("BJRequestTrafficSettings");
        const offSettings = $rootScope.$on("BJTrafficSettings", (_, payload) => {
            this.default = Object.assign({}, ghostDefaults, payload.data);
            if (!Array.isArray(this.default.models)) this.default.models = [];
            this.modelLabels = payload.models;
            this.hideModels = Object.values(payload.models).length <= 1;
            this.plateDesignOptions = [{ value: "", label: "Map Default" }].concat(
                (payload.plateDesigns || []).map((d) => ({
                    value: d.id,
                    label: d.name,
                }))
            );
            if (!this.dirty) {
                // apply form data if not dirty
                this.data = angular.copy(this.default);
                this.useGhost = this.data.backend === "ghost";
            }
            if (this.data.models.some((m) => payload.models[m] === undefined)) {
                // sanitize invalid traffic models
                this.data.models = this.data.models.filter((m) => {
                    return payload.models[m] !== undefined;
                });
                this.save();
            }
            updateModelOptions();
            updateWeights();
            updateShowSmartSelection();
            updateDirty();
            this.init = true;
        });
        const offWatch = $rootScope.$watch(
            () => [this.useGhost, this.data],
            () => {
                updateBackend();
                if (!this.init) return;
                updateShowSmartSelection();
                updateDirty();
            },
            true
        );
        this.$onDestroy = () => {
            if (typeof offSettings === "function") offSettings();
            if (typeof offWatch === "function") offWatch();
        };
        this.addModel = (evt) => {
            evt.stopPropagation();
            this.data.models.push(this.selectedModel);
            updateModelOptions();
            updateWeights();
            updateShowSmartSelection();
        };
        this.removeModel = (evt, model) => {
            evt.stopPropagation();
            this.data.models = this.data.models.filter((m) => m !== model);
            updateModelOptions();
            updateWeights();
            updateShowSmartSelection();
        };
        // matches Agent's Traffic Tool's own Rare/Medium/Common quick-set convention
        this.setRarity = (model, value) => {
            this.data.weights[model] = value;
        };
        this.save = () => {
            this.dirty = false;
            updateBackend();
            Object.keys(ghostDefaults).forEach((key) => {
                if (typeof ghostDefaults[key] === "number") this.data[key] = Number(this.data[key]);
            });
            this.data.ghostAllowServices = Boolean(this.data.ghostAllowServices);
            this.data.ghostAutoDistribute = Boolean(this.data.ghostAutoDistribute);
            this.data.enabled = Boolean(this.data.enabled);
            this.data.smartSelection = Boolean(this.data.smartSelection);
            this.data.amount = Number(this.data.amount);
            this.data.maxPerPlayer = Number(this.data.maxPerPlayer);
            this.data.parkedAmount = Number(this.data.parkedAmount);
            this.data.parkedMaxPerPlayer = Number(this.data.parkedMaxPerPlayer);
            beamjoyStore.send("BJTrafficSettings", [this.data]);
        };
        this.cancel = () => {
            this.data = angular.copy(this.default);
            this.useGhost = this.data.backend === "ghost";
        };
    },
});
