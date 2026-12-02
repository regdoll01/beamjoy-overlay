// Config > Arenas > Escort : the map's one Escort arena (ui/escortEditor.lua). The shared point-list
// editor is used for the two spawn lists AND for the arena's own finish points (route mode) : Escort
// has no waypoints of its own (it is a "Chase Clock" / "reach the finish" mode without gates), so
// those three lists are the only world-space content. Every gameplay default lives on the Settings
// tab. Leaving with unsaved changes goes through the shared unsaved-changes guard, the same
// confirmation as switching config tabs.
angular.module("beamjoy").component("bjConfigEscortArena", {
    templateUrl: "/ui/modModules/beamjoy/windows/config/escortArena/app.html",
    controller: function ($rootScope, $scope, $timeout, $filter, beamjoyStore, beamjoyNavGuard) {
        const translate = $filter("translate");

        this.SECTIONS = ["settings", "spawns", "finish"];
        this.activeSection = "settings";
        this.changeSection = (event, section) => {
            event.stopPropagation();
            this.activeSection = section;
        };

        // Shared <bj-point-list-editor> config. Rendering-only fields (color, hasDir) live in
        // ui/escortEditor.lua's own list specs, exactly like hunter/infected.
        this.spawnPointLists = [
            { key: "deliverySpawns", labelKey: "beamjoy.window.config.tabs.escortArena.deliverySpawn", min: 2 },
            { key: "interceptionSpawns", labelKey: "beamjoy.window.config.tabs.escortArena.interceptionSpawn", min: 2 },
        ];
        // The arena's own finish points (route mode). Same shared editor, own section : a finish
        // point is not a spawn, and route arenas need at least one before they can be enabled.
        this.finishPointLists = [
            { key: "finishGates", labelKey: "beamjoy.window.config.tabs.escortArena.finishGate", min: 1 },
        ];
        this.pointListEvents = {
            listsUpdate: "BJEditorEscortArenaListsUpdate",
            activeUpdate: "BJEditorEscortArenaActiveUpdate",
            select: "BJEditorEscortArenaSelect",
            create: "BJEditorEscortArenaCreate",
            delete: "BJEditorEscortArenaDelete",
            setToVehicle: "BJEditorEscortArenaSetToVehicle",
            teleportTo: "BJEditorEscortArenaTeleportTo",
            snapToGround: "BJEditorEscortArenaSnapToGround",
            snapMethod: "BJEditorEscortArenaSnapMethod",
            setSnapToGround: "BJEditorEscortArenaSetSnapToGround",
            setSnapMethod: "BJEditorEscortArenaSetSnapMethod",
            requestState: "BJEditorEscortArenaRequestState",
        };

        // Read-only point counts for the "not ready to enable" hints. The point-list editor
        // already receives this same snapshot ; listening here avoids duplicating the list state.
        this.deliverySpawnCount = 0;
        this.interceptionSpawnCount = 0;
        this.finishGateCount = 0;
        const offLists = $rootScope.$on("BJEditorEscortArenaListsUpdate", (_, lists) => {
            this.deliverySpawnCount = ((lists && lists.deliverySpawns) || []).length;
            this.interceptionSpawnCount = ((lists && lists.interceptionSpawns) || []).length;
            this.finishGateCount = ((lists && lists.finishGates) || []).length;
        });

        this.$onInit = () => {
            beamjoyStore.send("BJEditorEscortArenaOpen");
            beamjoyStore.send("BJVehiclePresetListRequest");
            beamjoyStore.send("BJEditorRaceListRequest");
        };

        const dirtyCheck = () => this.dirty;
        beamjoyNavGuard.set(dirtyCheck, translate("beamjoy.window.config.tabs.escortArena.confirmDiscard"));
        $scope.$on("$destroy", () => {
            beamjoyNavGuard.clear(dirtyCheck);
            beamjoyStore.send("BJEditorEscortArenaClose");
        });

        // VEHICLE PRESETS ------------------------------------------------------------------------
        this.vehiclePresets = [];
        this.vehiclePresetOptions = [];
        const rebuildVehiclePresetOptions = () => {
            this.vehiclePresetOptions = [
                { value: null, label: "beamjoy.window.config.tabs.escortArena.vehiclePool.none" },
                ...this.vehiclePresets.map((p) => ({ value: p.id, label: p.name })),
            ];
        };
        const offPresets = $rootScope.$on("BJVehiclePresetList", (_, presets) => {
            this.vehiclePresets = Array.isArray(presets) ? presets : [];
            rebuildVehiclePresetOptions();
        });

        this.openVehiclePresets = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJRequestOpenWindow", ["config"]);
            $rootScope.$broadcast("BJOpenTab", "vehiclePresets");
        };

        // ROUTE ----------------------------------------------------------------------------------
        // Route-mode target race (arena.raceId). Still meaningful when defaults.winCondition ===
        // "route" : it supplies the route preview name and the race's own start grid for the
        // delivery team, and it is a last-resort finish source for legacy arenas. The actual finish
        // points are authored on the Finish tab (`finishGates`) ; the list is fetched
        // unconditionally so the options are already there when the win condition is switched.
        this.races = [];
        this.raceOptions = [];
        this.raceId = null;
        this.raceName = null;
        // LEGACY single finish point (arena.finishPos) from an arena saved before finishGates
        // existed. Read-only here : the only action is clearing it, so an old arena can be migrated
        // to proper finish gates without keeping a stale hidden finish.
        this.finishPos = null;
        const rebuildRaceOptions = () => {
            this.raceOptions = [
                { value: null, label: "beamjoy.window.config.tabs.escortArena.route.none" },
                ...this.races.map((r) => ({ value: r.id, label: r.name })),
            ];
        };
        const offRaces = $rootScope.$on("BJEditorRaceList", (_, races) => {
            this.races = Array.isArray(races) ? races : [];
            rebuildRaceOptions();
        });
        this.openRaces = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJRequestOpenWindow", ["config"]);
            $rootScope.$broadcast("BJOpenTab", "races");
        };
        this.clearFinish = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJEditorEscortArenaClearFinish");
        };

        // Null means "unlimited" server-side. Same explicit option list as the lobby's start
        // panel so both screens agree on what 0 vs null mean.
        this.respawnLimitOptions = [
            { value: null, label: "beamjoy.window.config.tabs.escortArena.respawnLimit.unlimited" },
            ...Array.from({ length: 11 }, (_, i) => ({ value: i, label: String(i) })),
        ];

        // META -----------------------------------------------------------------------------------
        this.enabled = false;
        this.defaults = {};
        // Lua omits nil keys when serializing, so an unset optional preset/limit arrives as
        // `undefined` rather than `null`. Normalize them before they reach <bj-select> : its
        // "No restriction" / "Unlimited" options are explicit null values and would otherwise
        // not match, leaving the select blank.
        const normalizeDefaults = (defaults) => {
            const d = defaults || {};
            [
                "cargoVehiclePresetId",
                "deliveryVehiclePresetId",
                "interceptionVehiclePresetId",
                "deliveryRespawnLimit",
                "interceptionRespawnLimit",
            ].forEach((key) => {
                if (d[key] === undefined) d[key] = null;
            });
            if (d.roundDurationSec === undefined) d.roundDurationSec = 600;
            if (d.winCondition === undefined) d.winCondition = "timed";
            if (d.finishRadius === undefined) d.finishRadius = 30;
            if (d.spawnFinishClearanceM === undefined) d.spawnFinishClearanceM = 750;
            if (d.cargoRespawnEnabled === undefined) d.cargoRespawnEnabled = false;
            if (d.cargoRespawnLimit === undefined) d.cargoRespawnLimit = 1;
            if (d.cargoRespawnFreezeSec === undefined) d.cargoRespawnFreezeSec = 10;
            if (d.cargoRespawnBlockDistanceM === undefined) d.cargoRespawnBlockDistanceM = 150;
            if (d.usePredefinedSpawns === undefined) d.usePredefinedSpawns = true;
            return d;
        };
        let previousEnabled = null;
        let previousDefaults = null;
        let previousRaceId;
        const offMeta = $rootScope.$on("BJEditorEscortArenaMetaUpdate", (_, meta) => {
            meta = meta || {};
            this.enabled = meta.enabled === true;
            this.defaults = normalizeDefaults(meta.defaults);
            this.raceId = meta.raceId ?? null;
            this.raceName = meta.raceName || null;
            this.finishPos = meta.finishPos ?? null;
            previousEnabled = this.enabled;
            previousDefaults = angular.copy(this.defaults);
            previousRaceId = this.raceId;
        });

        this.dirty = false;
        const offDirty = $rootScope.$on("BJEditorDirty", (_, state) => {
            this.dirty = state === true;
        });

        this.save = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJEditorEscortArenaSave");
        };

        // Same 150 ms debounce as hunterArena/races : a fast slider drag becomes one send.
        const DEBOUNCE_MS = 150;
        let enabledTimeout = null;
        let defaultsTimeout = null;
        let raceTimeout = null;
        $scope.$watch(
            () => this.enabled,
            (val) => {
                if (previousEnabled === null) {
                    previousEnabled = val;
                    return;
                }
                if (val === previousEnabled) return;
                previousEnabled = val;
                if (enabledTimeout) $timeout.cancel(enabledTimeout);
                enabledTimeout = $timeout(() => {
                    beamjoyStore.send("BJEditorEscortArenaSetEnabled", [val]);
                }, DEBOUNCE_MS);
            }
        );
        $scope.$watch(
            () => this.defaults,
            (val) => {
                if (!previousDefaults) {
                    previousDefaults = angular.copy(val);
                    return;
                }
                if (angular.equals(val, previousDefaults)) return;
                previousDefaults = angular.copy(val);
                if (defaultsTimeout) $timeout.cancel(defaultsTimeout);
                defaultsTimeout = $timeout(() => {
                    beamjoyStore.send("BJEditorEscortArenaSetDefaults", [val]);
                }, DEBOUNCE_MS);
            },
            true
        );
        // The route race is its own message (BJEditorEscortArenaSetRaceId) rather than a defaults
        // key : it is a top-level arena field, not something the Settings form owns.
        $scope.$watch(
            () => this.raceId,
            (val) => {
                if (previousRaceId === undefined) {
                    previousRaceId = val;
                    return;
                }
                if (val === previousRaceId) return;
                previousRaceId = val;
                if (raceTimeout) $timeout.cancel(raceTimeout);
                raceTimeout = $timeout(() => {
                    beamjoyStore.send("BJEditorEscortArenaSetRaceId", [val]);
                }, DEBOUNCE_MS);
            }
        );
        $scope.$on("$destroy", () => {
            [offLists, offPresets, offRaces, offMeta, offDirty].forEach((off) => off());
            if (enabledTimeout) $timeout.cancel(enabledTimeout);
            if (defaultsTimeout) $timeout.cancel(defaultsTimeout);
            if (raceTimeout) $timeout.cancel(raceTimeout);
        });
    },
});
