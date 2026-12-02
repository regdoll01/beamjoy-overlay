// Activities > Escort : Escort has ONE arena per map (escort.lua mirrors a single object, unlike
// derby's list of arenas), so this section is the arena's own start panel rather than a list of
// cards. With a session on it switches to the shared lobby layout (the same one the race / hunter
// / infected / derby sections use) ; the round itself runs in beamjoy/escortRunner.lua, whose HUD
// and countdown are their own windows. A pure spectator has no participant row, so escortRunner
// sends BJEscortSpectateStatus instead of the normal session status.
angular.module("beamjoy").component("bjMainEscort", {
    templateUrl: "/ui/modModules/beamjoy/windows/main/escort/app.html",
    controller: function ($rootScope, $scope, $filter, beamjoyStore) {
        const translate = $filter("translate");

        this.canEditArena = () => beamjoyStore.permissions.hasAllPermissions(undefined, "EditEscortArenas");
        this.openArenaEditor = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJRequestOpenWindow", ["config"]);
            $rootScope.$broadcast("BJOpenTab", "escortArena");
        };

        // ARENA ----------------------------------------------------------------------------------
        // Trimmed arena summary from escort.lua : only enabled/route/spawn counts/defaults. Full
        // geometry is only ever needed by the in-world editor, never by this lobby panel.
        this.arena = { enabled: false, defaults: {} };
        const offArena = $rootScope.$on("BJEscortArenaInfo", (_, info) => {
            this.arena = info || { enabled: false, defaults: {} };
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
            // Lua can't distinguish an empty table from an empty object, so an emptied-out preset
            // list arrives as `{}` (truthy, but without .map) - same guard as hunter/app.js.
            this.vehiclePresets = Array.isArray(presets) ? presets : [];
            rebuildVehiclePresetOptions();
        });

        // Null means "unlimited" server-side (see BJEscortDefaults.deliveryRespawnLimit). An
        // explicit null option is clearer than an overloaded 0 slider value, because 0 already
        // means "no respawns at all".
        this.respawnLimitOptions = [
            { value: null, label: "beamjoy.window.config.tabs.escortArena.respawnLimit.unlimited" },
            ...Array.from({ length: 11 }, (_, i) => ({ value: i, label: String(i) })),
        ];

        // OPEN SESSIONS --------------------------------------------------------------------------
        this.sessions = [];
        const offSessions = $rootScope.$on("BJEscortOpenSessions", (_, sessions) => {
            this.sessions = Array.isArray(sessions) ? sessions : [];
        });

        // SESSION STATUS / LOBBY -----------------------------------------------------------------
        this.status = null;
        this.slots = [];
        this.allReady = false;
        const offStatus = $rootScope.$on("BJEscortSessionStatus", (_, status) => {
            this.status = status || null;
            if (!this.status) this.showSettings = false;
            const s = this.status;
            this.allReady = !!s && Array.isArray(s.participants) && s.participants.length > 0 &&
                s.participants.every((p) => p.ready);
            buildSlots();
        });
        const buildSlots = () => {
            const s = this.status;
            if (!s) return (this.slots = []);
            const rows = (s.participants || []).map((p, i) => ({
                key: `p${p.playerID}`,
                num: i + 1,
                player: p,
                ready: this.isReady(p),
            }));
            if (s.state === "LOBBY") {
                for (let i = rows.length; i < (s.maxParticipants || 0); i++) {
                    rows.push({ key: `o${i}`, num: i + 1, open: true });
                }
            }
            this.slots = rows;
        };
        // your own row follows the status push's own ready flag
        this.isReady = (player) => {
            const s = this.status;
            const self = beamjoyStore.players.self;
            const isSelf = (self && String(player.playerID) === String(self.playerID)) ||
                (s && s.isStarter && String(player.playerID) === String(s.starterID));
            if (s && isSelf) return !!s.ready;
            return player.ready === true;
        };
        // what a row shows next to the name once roles are assigned
        this.slotDetail = (p) => {
            if (!p.team) return "";
            return translate(`beamjoy.window.escortHud.role.${p.isCargo ? "cargo" : p.team}`);
        };
        this.lobbyLine = () => {
            const s = this.status;
            if (!s) return "";
            return `${s.participantCount || 0}/${s.maxParticipants || 0} ${translate("beamjoy.window.main.tabs.escort.joined")}`;
        };

        const mmss = (sec) => {
            sec = Math.max(0, Math.round(Number(sec) || 0));
            return `${Math.floor(sec / 60)}:${String(sec % 60).padStart(2, "0")}`;
        };
        // the same object while unchanged : ng-if watches it by reference
        let timerCache = null;
        const timer = (label, value) => {
            if (!timerCache || timerCache.label !== label || timerCache.value !== value) timerCache = { label, value };
            return timerCache;
        };
        this.countdownSeconds = null;
        this.countdownWaiting = false;
        this.countdownChoosingOwn = false;
        const offCountdown = $rootScope.$on("BJEscortCountdown", (_, data) => {
            data = data || {};
            if (!data.active) {
                this.countdownSeconds = null;
                this.countdownWaiting = false;
                this.countdownChoosingOwn = false;
                return;
            }
            // the respawn freeze and the winner popup share this event : neither is a start timer
            if (data.mode === "respawn" || data.finished) {
                this.countdownSeconds = null;
                this.countdownWaiting = false;
                this.countdownChoosingOwn = false;
                return;
            }
            this.countdownWaiting = !!data.waiting;
            this.countdownChoosingOwn = !!data.choosingOwn;
            this.countdownSeconds = (this.countdownWaiting || this.countdownChoosingOwn) ? null : data.seconds;
        });
        this.lobbyTimer = () => {
            const s = this.status;
            if (!s) return null;
            if (s.state === "COUNTDOWN" && this.countdownSeconds !== null) {
                return timer("beamjoy.window.main.tabs.escort.startingIn", `${this.countdownSeconds}`);
            }
            if (s.state === "LOBBY" && this.allReady && s.gridReadySecondsLeft != null) {
                return timer("beamjoy.window.main.tabs.escort.startingIn", mmss(s.gridReadySecondsLeft));
            }
            if (s.state === "LOBBY" && s.gridTimeoutSecondsLeft != null) {
                return timer("beamjoy.window.main.tabs.escort.lobbyClosesIn", mmss(s.gridTimeoutSecondsLeft));
            }
            return null;
        };

        this.showSettings = false;
        this.toggleSettings = (event) => {
            event.stopPropagation();
            this.showSettings = !this.showSettings;
        };

        // SPECTATING -----------------------------------------------------------------------------
        this.spectating = { active: false };
        const offSpectate = $rootScope.$on("BJEscortSpectateStatus", (_, data) => {
            this.spectating = data || { active: false };
        });

        // START ----------------------------------------------------------------------------------
        this.starting = false;
        this.startOptions = null;
        this.openStart = (event) => {
            event.stopPropagation();
            const d = this.arena.defaults || {};
            this.starting = true;
            this.startOptions = {
                minSpeed: d.minSpeed ?? 30,
                speedTimeoutSec: d.speedTimeoutSec ?? 5,
                teamAssignMode: d.teamAssignMode || "random",
                cargoVehiclePresetId: d.cargoVehiclePresetId || null,
                deliveryVehiclePresetId: d.deliveryVehiclePresetId || null,
                interceptionVehiclePresetId: d.interceptionVehiclePresetId || null,
                randomizeVehiclePool: d.randomizeVehiclePool === true,
                deliveryRespawnEnabled: d.deliveryRespawnEnabled !== false,
                deliveryRespawnDelaySec: d.deliveryRespawnDelaySec ?? 10,
                deliveryRespawnLimit: d.deliveryRespawnLimit ?? null,
                interceptionRespawnEnabled: d.interceptionRespawnEnabled !== false,
                interceptionRespawnDelaySec: d.interceptionRespawnDelaySec ?? 10,
                interceptionRespawnLimit: d.interceptionRespawnLimit ?? null,
                overtimeDistanceM: d.overtimeDistanceM ?? 200,
                overtimeDurationSec: d.overtimeDurationSec ?? 30,
                gridTimeout: d.gridTimeout ?? 180,
                gridReadyTimeout: d.gridReadyTimeout ?? 10,
                countdown: d.countdown ?? 10,
                roundDurationSec: d.roundDurationSec ?? 600,
                vehicleConfirmTimeout: d.vehicleConfirmTimeout ?? 20,
            };
        };
        this.cancelStart = (event) => {
            event.stopPropagation();
            this.starting = false;
            this.startOptions = null;
        };
        this.confirmStart = (event) => {
            event.stopPropagation();
            if (!this.startOptions) return;
            beamjoyStore.send("BJEscortStart", [this.startOptions]);
            this.starting = false;
            this.startOptions = null;
        };

        // ACTIONS --------------------------------------------------------------------------------
        this.joinSession = (event, session) => {
            event.stopPropagation();
            beamjoyStore.send("BJEscortJoin", [session.id]);
        };
        this.spectateSession = (event, session) => {
            event.stopPropagation();
            beamjoyStore.send("BJEscortSpectate", [session.id]);
        };
        this.stopSpectating = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJEscortStopSpectate");
        };
        this.setReady = (event, state) => {
            event.stopPropagation();
            beamjoyStore.send("BJEscortReady", [state]);
        };
        this.leaveSession = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJEscortLeave", [this.status && this.status.id]);
        };
        this.cancelSession = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJEscortCancel", [this.status && this.status.id]);
        };

        this.$onInit = () => {
            beamjoyStore.send("BJEscortArenaInfoRequest");
            beamjoyStore.send("BJVehiclePresetListRequest");
            beamjoyStore.send("BJEscortSessionStatusRequest");
            beamjoyStore.send("BJEscortOpenSessionsRequest");
            beamjoyStore.send("BJEscortCountdownRequest");
            beamjoyStore.send("BJEscortSpectateStatusRequest");
        };

        $scope.$on("$destroy", () => {
            [offArena, offPresets, offSessions, offStatus, offCountdown, offSpectate].forEach((off) => off());
        });
    },
});
