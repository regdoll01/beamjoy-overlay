// Activities > Football : saved arenas on the current map plus the shared lobby layout once a
// session exists.
// The live match itself (ball prop, teleports, goals) runs in footballRunner.lua ; this component
// only reads full session snapshots and compact timer ticks, and sends the start / join / ready /
// leave / cancel actions.
angular.module("beamjoy").component("bjMainFootball", {
    templateUrl: "/ui/modModules/beamjoy/windows/main/football/app.html",
    controller: function ($rootScope, $scope, $filter, beamjoyStore, beamjoyFootballResults, beamjoyInfoPanel) {
        const translate = $filter("translate");

        this.lastResult = beamjoyFootballResults.latest();
        const offResults = $rootScope.$on("BJFootballResultsUpdated", () => {
            this.lastResult = beamjoyFootballResults.latest();
        });
        this.openResults = (event) => {
            event.stopPropagation();
            if (this.lastResult) beamjoyFootballResults.open(beamjoyInfoPanel, this.lastResult.id);
        };

        this.canEditArena = () =>
            beamjoyStore.permissions.hasAllPermissions(undefined, "EditFootballArenas");
        this.openArenaEditor = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJRequestOpenWindow", ["config"]);
            $rootScope.$broadcast("BJOpenTab", "footballArena");
        };

        // ARENA ----------------------------------------------------------------------------------
        this.arenas = [];
        this.arena = { exists: false, enabled: false, defaults: {} };
        this.vehiclePresets = [];
        this.vehiclePresetOptions = [];
        const offPresets = $rootScope.$on("BJVehiclePresetList", (_, presets) => {
            this.vehiclePresets = Array.isArray(presets) ? presets : [];
            this.vehiclePresetOptions = this.vehiclePresets.map((p) => ({ value: p.id, label: p.name }));
        });
        const offArena = $rootScope.$on("BJFootballArenaInfo", (_, info) => {
            const list = info && Array.isArray(info.arenas) ? info.arenas :
                (info && info.exists ? [info] : []);
            this.arenas = list;
            this.arena = {
                exists: list.length > 0,
                enabled: list.some((arena) => arena.enabled === true),
                defaults: {},
            };
        });

        // OPEN SESSIONS --------------------------------------------------------------------------
        this.sessions = [];
        this.arenaAvailability = {};
        const offSessions = $rootScope.$on("BJFootballSessions", (_, sessions) => {
            this.sessions = Array.isArray(sessions) ? sessions : [];
        });
        const offAvailability = $rootScope.$on("BJFootballArenaAvailability", (_, availability) => {
            const map = {};
            if (Array.isArray(availability)) {
                availability.forEach((entry) => {
                    if (entry && entry.arenaId != null) {
                        map[String(entry.arenaId)] = entry;
                    }
                });
            } else if (availability && typeof availability === "object") {
                Object.entries(availability).forEach(([key, entry]) => {
                    if (entry && typeof entry === "object") {
                        const id = entry.arenaId != null ? entry.arenaId : key;
                        map[String(id)] = entry;
                    }
                });
            }
            this.arenaAvailability = map;
        });
        this.getArenaAvailability = (arena) => {
            if (!arena || arena.id == null) return null;
            return this.arenaAvailability[String(arena.id)] || this.arenaAvailability[arena.id] || null;
        };
        this.isArenaUnavailable = (arena) => {
            const info = this.getArenaAvailability(arena);
            return !!info && info.available === false;
        };
        this.arenaUnavailableReason = (arena) => {
            const info = this.getArenaAvailability(arena);
            return info && info.available === false && info.reason ? info.reason : null;
        };
        this.canStartArena = (arena) => !!arena && arena.enabled === true && !this.isArenaUnavailable(arena);

        // SESSION --------------------------------------------------------------------------------
        this.status = null;
        this.slots = [];
        this.resultRows = [];
        const offStatus = $rootScope.$on("BJFootballSession", (_, session) => {
            this.status = session || null;
            if (this.status) {
                this.startingArena = null;
                this.startOptions = null;
            } else {
                this.showSettings = false;
            }
            buildSlots();
        });
        const offTick = $rootScope.$on("BJFootballSessionTick", (_, tick) => {
            if (!this.status || !tick || this.status.id !== tick.id) return;
            ["state", "participantCount", "maxParticipants", "score", "scoreLimit", "ballEpoch",
                "lastGoal", "kickoffFrozen", "kickoffFreezeSecondsLeft", "goalResetSecondsLeft",
                "countdownSecondsLeft", "gridReadySecondsLeft", "gridTimeoutSecondsLeft",
                "matchSecondsLeft"].forEach((key) => {
                if (tick[key] !== undefined) this.status[key] = tick[key] === false ? null : tick[key];
            });
            if (Array.isArray(tick.participantStats)) {
                const byId = new Map(tick.participantStats.map((row) => [String(row.playerID), row]));
                (this.status.participants || []).forEach((player) => {
                    const stats = byId.get(String(player.playerID));
                    if (!stats) return;
                    player.goals = stats.goals || 0;
                    player.ownGoals = stats.ownGoals || 0;
                    player.touches = stats.touches || 0;
                });
            }
        });

        const self = () => beamjoyStore.players.self || null;
        const samePlayer = (player, me) =>
            !!player && !!me &&
            (String(player.playerID) === String(me.playerID) ||
                (!!me.playerName && player.playerName === me.playerName));

        // the local player's own participant row (nil in LOBBY before teams exist / once left)
        this.me = () => {
            const s = this.status;
            const mine = self();
            if (!s || !Array.isArray(s.participants) || !mine) return null;
            return s.participants.find((p) => samePlayer(p, mine)) || null;
        };
        this.isStarter = () => {
            const s = this.status;
            const mine = self();
            return !!s && !!mine && String(s.starterID) === String(mine.playerID);
        };

        const buildSlots = () => {
            const s = this.status;
            if (!s) {
                this.slots = [];
                this.resultRows = [];
                return;
            }
            const rows = (s.participants || []).map((p, i) => ({
                key: `p${p.playerID}`,
                num: i + 1,
                player: p,
            }));
            if (s.state === "LOBBY") {
                for (let i = rows.length; i < (s.maxParticipants || 0); i++) {
                    rows.push({ key: `o${i}`, num: i + 1, open: true });
                }
            }
            this.slots = rows;

            // The retained FINISHED snapshot uses resultParticipants so players who left during
            // the match still appear. Deduplicate on player+name: repeated snapshots/reconnects
            // must not add the same result twice, while a reused numeric playerID with another
            // name remains a separate person.
            const source = Array.isArray(s.resultParticipants) ? s.resultParticipants :
                (Array.isArray(s.participants) ? s.participants : []);
            const byKey = new Map();
            source.forEach((p, index) => {
                if (!p) return;
                const key = `${p.playerID != null ? p.playerID : `i${index}`}|${p.playerName || ""}`;
                const previous = byKey.get(key);
                if (!previous || (previous.left === true && p.left !== true)) {
                    byKey.set(key, { ...p, key });
                }
            });
            this.resultRows = [...byKey.values()];
        };

        this.teamLabel = (team) =>
            team ? translate(`beamjoy.window.main.tabs.football.team.${team}`) : "";
        this.slotDetail = (p) => {
            if (!p || !p.team) return "";
            const parts = [this.teamLabel(p.team)];
            if (p.vehicleModel) parts.unshift(p.vehicleModel);
            return parts.join(" · ");
        };
        this.playerName = (p) => (p && (p.displayName || p.playerName)) || "";
        this.scoreLine = () => {
            const s = this.status;
            if (!s || !Array.isArray(s.score)) return "";
            return `${this.teamLabel(1)} ${s.score[0] || 0} : ${s.score[1] || 0} ${this.teamLabel(2)}`;
        };

        const mmss = (sec) => {
            sec = Math.max(0, Math.round(Number(sec) || 0));
            return `${Math.floor(sec / 60)}:${String(sec % 60).padStart(2, "0")}`;
        };
        // the same object while unchanged : ng-if watches it by reference
        let timerCache = null;
        const timer = (label, value) => {
            if (!timerCache || timerCache.label !== label || timerCache.value !== value)
                timerCache = { label, value };
            return timerCache;
        };
        this.lobbyTimer = () => {
            const s = this.status;
            if (!s) return null;
            if (s.state === "LOBBY" && s.gridReadySecondsLeft != null) {
                return timer("beamjoy.window.main.tabs.football.startingWhenReady", `${s.gridReadySecondsLeft}`);
            }
            if (s.state === "LOBBY" && s.gridTimeoutSecondsLeft != null) {
                return timer("beamjoy.window.main.tabs.football.lobbyClosesIn", `${s.gridTimeoutSecondsLeft}`);
            }
            if (s.state === "COUNTDOWN" && s.countdownSecondsLeft != null) {
                return timer("beamjoy.window.main.tabs.football.startingIn", `${s.countdownSecondsLeft}`);
            }
            if (s.state === "PLAY" && s.matchSecondsLeft != null) {
                return timer("beamjoy.window.main.tabs.football.timeLeft", mmss(s.matchSecondsLeft));
            }
            return null;
        };
        this.goalResetSeconds = () => this.status && this.status.goalResetSecondsLeft;

        this.showSettings = false;
        this.toggleSettings = (event) => {
            event.stopPropagation();
            this.showSettings = !this.showSettings;
        };

        // ACTIONS --------------------------------------------------------------------------------
        this.start = (event, arena) => {
            event.stopPropagation();
            if (!this.canStartArena(arena)) return;
            this.startingArena = arena;
            const d = arena.defaults || {};
            this.startOptions = {
                vehiclePresetId: arena.vehiclePresetId || null,
                matchDurationSec: d.matchDurationSec ?? 300,
                scoreLimit: d.scoreLimit ?? 5,
                countdown: d.countdown ?? 5,
                goalResetDelaySec: d.goalResetDelaySec ?? 2,
                kickoffFreezeSec: d.kickoffFreezeSec ?? 2,
                respawnFreezeSec: d.respawnFreezeSec ?? 2,
                allowJoinInProgress: d.allowJoinInProgress === true,
                goalCollision: d.goalCollision === true,
                gridReadyTimeout: d.gridReadyTimeout ?? 15,
                gridTimeout: d.gridTimeout ?? 120,
            };
        };
        this.cancelStart = (event) => {
            event.stopPropagation();
            this.startingArena = null;
            this.startOptions = null;
        };
        this.confirmStart = (event) => {
            event.stopPropagation();
            if (!this.startingArena || !this.startOptions) return;
            if (!this.canStartArena(this.startingArena)) {
                this.startingArena = null;
                this.startOptions = null;
                return;
            }
            beamjoyStore.send("BJFootballStart", [this.startingArena.id, this.startOptions]);
            this.startingArena = null;
            this.startOptions = null;
        };
        this.joinSession = (event, session) => {
            event.stopPropagation();
            beamjoyStore.send("BJFootballJoin", [session.id]);
        };
        this.setReady = (event) => {
            event.stopPropagation();
            const me = this.me();
            beamjoyStore.send("BJFootballReady", [!me || !me.ready]);
        };
        this.leaveSession = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJFootballLeave");
        };
        this.cancelSession = (event) => {
            event.stopPropagation();
            beamjoyStore.send("BJFootballCancel");
        };

        this.$onInit = () => {
            beamjoyStore.send("BJFootballArenaInfoRequest");
            beamjoyStore.send("BJFootballSessionsRequest");
            beamjoyStore.send("BJFootballSessionStatusRequest");
            beamjoyStore.send("BJVehiclePresetListRequest");
        };

        $scope.$on("$destroy", () => {
            [offArena, offPresets, offSessions, offAvailability, offStatus, offTick, offResults].forEach((off) => off());
        });
    },
});
