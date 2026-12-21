// Config > Arenas > Football. Scalar fields are mirrored by ui/footballEditor.lua;
// geometry is edited through the shared point-list editor.
angular.module("beamjoy").component("bjConfigFootballArena", {
    templateUrl: "/ui/modModules/beamjoy/windows/config/footballArena/app.html",
    controller: function ($rootScope, $scope, $filter, $timeout, beamjoyStore, beamjoyNavGuard) {
        const t = $filter("translate");
        this.SECTIONS = ["settings", "spawns", "boundary"];
        this.activeSection = "settings";
        this.changeSection = (event, section) => {
            event.stopPropagation();
            this.activeSection = section;
        };
        this.points = [
            { key: "team1Spawns", labelKey: "beamjoy.window.config.tabs.footballArena.team1Spawn", min: 1 },
            { key: "team2Spawns", labelKey: "beamjoy.window.config.tabs.footballArena.team2Spawn", min: 1 },
            { key: "ballSpawn", labelKey: "beamjoy.window.config.tabs.footballArena.ballSpawn", min: 1, max: 1 },
            { key: "goal1", labelKey: "beamjoy.window.config.tabs.footballArena.goal1", min: 1, max: 1 },
            { key: "goal2", labelKey: "beamjoy.window.config.tabs.footballArena.goal2", min: 1, max: 1 },
        ];
        this.pointEvents = {
            listsUpdate: "BJEditorFootballArenaListsUpdate", activeUpdate: "BJEditorFootballArenaActiveUpdate",
            select: "BJEditorFootballArenaSelect", create: "BJEditorFootballArenaCreate",
            delete: "BJEditorFootballArenaDeletePoint", setToVehicle: "BJEditorFootballArenaSetToVehicle",
            teleportTo: "BJEditorFootballArenaTeleportTo", snapToGround: "BJEditorFootballArenaSnapToGround",
            snapMethod: "BJEditorFootballArenaSnapMethod", setSnapToGround: "BJEditorFootballArenaSetSnapToGround",
            setSnapMethod: "BJEditorFootballArenaSetSnapMethod", requestState: "BJEditorFootballArenaRequestState",
        };
        this.meta = { name: "", defaults: {}, goalSizes: [{}, {}] };
        this.arenaOptions = [];
        const offArenas = $rootScope.$on("BJEditorFootballArenaList", (_, arenas) => {
            this.arenaOptions = (Array.isArray(arenas) ? arenas : []).map((arena) => ({
                value: arena.id,
                label: arena.name || `Arena ${arena.id}`,
            }));
        });
        this.vehiclePresets = [];
        this.vehiclePresetOptions = [];
        const rebuildVehiclePresetOptions = () => {
            this.vehiclePresetOptions = [
                { value: null, label: "beamjoy.window.config.tabs.footballArena.vehiclePreset.none" },
                ...this.vehiclePresets.map((p) => ({ value: p.id, label: p.name })),
            ];
        };
        const offPresets = $rootScope.$on("BJVehiclePresetList", (_, presets) => {
            this.vehiclePresets = Array.isArray(presets) ? presets : [];
            rebuildVehiclePresetOptions();
        });
        this.dirty = false;
        // bj-toggle is a model-only component and does not implement ng-change. Track its model
        // explicitly (same pattern as the crew and arena editors) so the Lua editor receives the
        // enabled/default toggles before Save serializes the arena.
        let hasMeta = false;
        let previousEnabled = false;
        let previousAllowJoinInProgress = false;
        let previousGoalCollision = false;
        const offMeta = $rootScope.$on("BJEditorFootballArenaMetaUpdate", (_, meta) => {
            this.meta = meta || this.meta;
            if (!this.meta.defaults) this.meta.defaults = {};
            if (!this.meta.goalSizes) this.meta.goalSizes = [{ width: 8, height: 3, depth: 2 }, { width: 8, height: 3, depth: 2 }];
            if (this.meta.vehiclePresetId === undefined) this.meta.vehiclePresetId = null;
            previousEnabled = this.meta.enabled === true;
            previousAllowJoinInProgress = this.meta.defaults.allowJoinInProgress === true;
            previousGoalCollision = this.meta.defaults.goalCollision === true;
            hasMeta = true;
        });
        const offDirty = $rootScope.$on("BJEditorDirty", (_, dirty) => { this.dirty = dirty === true; });
        this.send = (event, value) => beamjoyStore.send(event, value === undefined ? [] : [value]);
        this.setName = () => this.send("BJEditorFootballArenaSetName", this.meta.name);
        this.setEnabled = () => this.send("BJEditorFootballArenaSetEnabled", this.meta.enabled);
        this.setVehiclePreset = (value) => {
            this.meta.vehiclePresetId = value;
            this.send("BJEditorFootballArenaSetVehiclePreset", value);
        };
        this.setDefaults = () => this.send("BJEditorFootballArenaSetDefaults", this.meta.defaults);
        this.setSizes = () => this.send("BJEditorFootballArenaSetGoalSizes", this.meta.goalSizes);
        this.setBounds = () => this.send("BJEditorFootballArenaSetBounds", this.meta.bounds);
        this.createBounds = () => this.send("BJEditorFootballArenaCreateBounds");
        this.removeBounds = () => this.send("BJEditorFootballArenaSetBounds", null);
        this.save = () => this.send("BJEditorFootballArenaSave");
        this.deleteArena = () => this.send("BJEditorFootballArenaDelete");
        this.selectArena = (value) => {
            if (value == null) return;
            if (this.dirty) {
                const selectedId = this.meta.id;
                $timeout(() => { this.meta.id = selectedId; }, 0);
                return;
            }
            this.meta.id = value;
            this.send("BJEditorFootballSelectSavedArena", value);
        };
        this.newArena = () => {
            if (this.dirty) return;
            this.send("BJEditorFootballArenaNew");
        };
        this.openVehiclePresets = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJRequestOpenWindow", ["config"]);
            $rootScope.$broadcast("BJOpenTab", "vehiclePresets");
        };
        this.$onInit = () => {
            this.send("BJEditorFootballArenaOpen");
            beamjoyStore.send("BJFootballArenaInfoRequest");
            beamjoyStore.send("BJVehiclePresetListRequest");
        };
        $scope.$watch(() => this.meta.enabled, (value) => {
            if (!hasMeta) return;
            value = value === true;
            if (value === previousEnabled) return;
            previousEnabled = value;
            this.send("BJEditorFootballArenaSetEnabled", value);
        });
        $scope.$watch(() => this.meta.defaults && this.meta.defaults.allowJoinInProgress, (value) => {
            if (!hasMeta) return;
            value = value === true;
            if (value === previousAllowJoinInProgress) return;
            previousAllowJoinInProgress = value;
            this.meta.defaults.allowJoinInProgress = value;
            this.send("BJEditorFootballArenaSetDefaults", this.meta.defaults);
        });
        $scope.$watch(() => this.meta.defaults && this.meta.defaults.goalCollision, (value) => {
            if (!hasMeta) return;
            value = value === true;
            if (value === previousGoalCollision) return;
            previousGoalCollision = value;
            this.meta.defaults.goalCollision = value;
            this.send("BJEditorFootballArenaSetDefaults", this.meta.defaults);
        });
        const dirty = () => this.dirty;
        beamjoyNavGuard.set(dirty, t("beamjoy.window.config.tabs.footballArena.confirmDiscard"));
        $scope.$on("$destroy", () => {
            beamjoyNavGuard.clear(dirty);
            this.send("BJEditorFootballArenaClose");
            offMeta(); offDirty(); offPresets(); offArenas();
        });
    },
});
