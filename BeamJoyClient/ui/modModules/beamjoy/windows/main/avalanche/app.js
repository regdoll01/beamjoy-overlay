angular.module("beamjoy").component("bjMainAvalanche", {
    templateUrl: "/ui/modModules/beamjoy/windows/main/avalanche/app.html",
    controller: function ($rootScope, $scope, beamjoyStore, $filter) {
        this.state = { active: false };
        // bj-select's one-way options binding must stay referentially stable between
        // server updates. A map() call in the template creates a new array on every
        // digest, so Angular repeatedly updates/rebuilds the select while opening it.
        this.trackOptions = [];
        this.difficultyOptions = [];
        const off = $rootScope.$on("BJAvalancheState", (_, state) => {
            this.state = state || { active: false };
            this.trackOptions = this.tracks().map((track) => ({ value: track.id, label: track.id }));
            const difficulties = this.state.difficulties || {};
            const availability = this.state.poolAvailability && this.state.poolAvailability.byDifficulty || {};
            const unavailableTag = $filter("translate")("beamjoy.window.main.tabs.avalanche.unavailableTag");
            this.difficultyOptions = Object.keys(difficulties).sort((a, b) =>
                difficulties[a].poolSize - difficulties[b].poolSize || a.localeCompare(b)).map((value) => {
                const baseLabel = $filter("translate")(`beamjoy.window.main.tabs.avalanche.difficulty.${value}`);
                const entry = availability[value];
                return {
                    value,
                    label: entry && entry.available === false ? `${baseLabel} (${unavailableTag})` : baseLabel,
                };
            });
            if (this.state.trackId) this.selectedTrack = this.state.trackId;
            this.difficulty = this.state.difficulty || "medium";
            const preset = (this.state.difficulties || {})[this.difficulty] || {};
            this.poolSize = Number(this.state.poolSize ?? preset.poolSize ?? 8);
            this.releaseInterval = Number(this.state.releaseInterval ?? preset.intervalSeconds ?? 3);
            this.roundDurationSec = Number(this.state.roundDurationSec ?? 180);
            this.propGhostSec = Number(this.state.propGhostSec ?? 3);
            this.syncCreate();
        });
        this.self = () => beamjoyStore.players.self || null;
        this.me = () => {
            const player = this.self();
            return player && (this.state.participants || []).find((p) =>
                String(p.playerID) === String(player.playerID) ||
                (!!player.playerName && p.playerName === player.playerName));
        };
        this.isHost = () => {
            const player = this.self();
            return !!player && String(this.state.hostID) === String(player.playerID);
        };
        // ---- Create-lobby form: every bound and preset comes from the server snapshot. ----
        this.createTrackId = null;
        this.createDifficulty = null;
        this.createPoolSize = null;
        this.createInterval = null;
        this.createRoundDurationSec = null;
        this.createPropGhostSec = null;
        const toNumber = (value) => (value === null || value === undefined || value === "" ? NaN : Number(value));
        this.difficultyList = () => {
            const presets = this.state.difficulties || {};
            return Object.keys(presets).sort((a, b) =>
                presets[a].poolSize - presets[b].poolSize || a.localeCompare(b));
        };
        this.createPreset = () => (this.state.difficulties || {})[this.createDifficulty] || null;
        this.poolSizeBounds = () => ({ min: Number(this.state.poolSizeMin), max: Number(this.state.poolSizeMax) });
        this.roundDurationBounds = () => ({ min: Number(this.state.roundDurationMin), max: Number(this.state.roundDurationMax) });
        this.propGhostBounds = () => ({ min: Number(this.state.propGhostMin), max: Number(this.state.propGhostMax) });
        // Interval is bounded by the catalog and by the selected preset, as the server validates both.
        this.intervalBounds = () => {
            const preset = this.createPreset() || {};
            return {
                min: Math.max(Number(this.state.intervalMin), Number(preset.intervalMin ?? -Infinity)),
                max: Math.min(Number(this.state.intervalMax), Number(preset.intervalMax ?? Infinity)),
            };
        };
        this.allowedProps = (trackId, difficulty) => {
            const preset = (this.state.difficulties || {})[difficulty];
            const entries = Array.isArray(this.state.propCatalog) ? this.state.propCatalog : [];
            const out = [];
            for (const prop of (preset && preset.props) || []) {
                const entry = entries.find((item) => item.model === prop.model && item.config === prop.config);
                if (entry && entry.enabled === true && entry.verifiedTracks && entry.verifiedTracks[trackId] === true) {
                    out.push(entry);
                }
            }
            return out;
        };
        this.createProps = () => this.allowedProps(this.createTrackId, this.createDifficulty);
        this.propLabel = (prop) => {
            const prefix = "beamjoy.window.main.tabs.avalanche.props.";
            const translateOrFallback = (key, fallback) => {
                const translated = $filter("translate")(prefix + key);
                return translated === prefix + key ? fallback : translated;
            };
            return `${translateOrFallback(`model.${prop.model}`, prop.model)} / ${translateOrFallback(`config.${prop.config}`, prop.config)}`;
        };
        this.trackPropCount = (track) => this.allowedProps(track.id, this.createDifficulty).length;
        this.occupiedSlots = () => {
            const value = Number(this.state.occupiedSlots);
            return Number.isFinite(value) ? value : null;
        };
        this.maxSlots = () => {
            const value = Number(this.state.maxSlots);
            return Number.isFinite(value) && value > 0 ? value : null;
        };
        this.drainingSlots = () => {
            const value = Number(this.state.drainingSlots);
            return Number.isFinite(value) && value > 0 ? value : 0;
        };
        this.hasSlotLimitInfo = () => this.maxSlots() !== null && this.occupiedSlots() !== null;
        this.externallyBlocked = () => this.state.canCreate === false
            && this.hasSlotLimitInfo()
            && this.occupiedSlots() < this.maxSlots();
        this.slotsFull = () => {
            if (this.state.canCreate === false) return true;
            return this.hasSlotLimitInfo() && this.occupiedSlots() >= this.maxSlots();
        };
        this.createFreeCapacity = () => {
            const info = this.state.createAvailability;
            return info && typeof info.freeCapacity === "number" ? info.freeCapacity : null;
        };
        this.createProblem = () => {
            if (this.state.awaitingCleanup) return "prop_cleanup_pending";
            if (this.slotsFull()) return "no_spatial_slot";
            if (!this.createTrackId || !this.createPreset()) return "prop_catalog_unavailable";
            if (!this.createProps().length) return "prop_catalog_unavailable";
            const size = toNumber(this.createPoolSize);
            const interval = toNumber(this.createInterval);
            const duration = toNumber(this.createRoundDurationSec);
            const ghost = toNumber(this.createPropGhostSec);
            const sb = this.poolSizeBounds();
            const ib = this.intervalBounds();
            const db = this.roundDurationBounds();
            const gb = this.propGhostBounds();
            if (!Number.isInteger(size) || size < sb.min || size > sb.max
                || !(interval >= ib.min && interval <= ib.max)
                || !Number.isInteger(duration) || duration < db.min || duration > db.max
                || !Number.isInteger(ghost * 2) || ghost < gb.min || ghost > gb.max) return "invalid_pool_settings";
            const info = this.state.createAvailability;
            if (!info) return null;
            if (info.reason) return info.reason;
            if (typeof info.freeCapacity !== "number" || info.freeCapacity < size) return "native_vehicle_capacity";
            return null;
        };
        // The server rejects Create with prop_cleanup_pending while this player's previous round is cleaning up.
        this.canOpenCreate = (track) => !!track && this.tracks().some((item) => item.id === track.id)
            && !this.state.sessionId && !this.state.cleanupPending && !this.state.awaitingCleanup
            && !this.slotsFull()
            && (!this.state.settings || this.state.settings.enabled !== false);
        this.canCreate = () => !this.state.sessionId && !this.createProblem() && !this.state.cleanupPending && !this.state.awaitingCleanup
            && !this.slotsFull()
            && (!this.state.settings || this.state.settings.enabled !== false);
        this.openCreate = (id) => {
            const track = this.tracks().find((item) => item.id === id);
            if (!this.canOpenCreate(track)) return;
            this.createTrackId = id;
        };
        this.cancelCreate = () => { this.createTrackId = null; };
        this.selectCreateDifficulty = (difficulty) => {
            const preset = (this.state.difficulties || {})[difficulty];
            if (!preset) return;
            this.createDifficulty = difficulty;
            this.createPoolSize = preset.poolSize;
            this.createInterval = preset.intervalSeconds;
        };
        this.syncCreate = () => {
            const tracks = this.tracks();
            if (!tracks.some((track) => track.id === this.createTrackId) || this.state.sessionId) this.cancelCreate();
            const presets = this.state.difficulties || {};
            if (!presets[this.createDifficulty]) {
                const list = this.difficultyList();
                const preferred = presets.medium ? "medium" : list[0];
                if (preferred) this.selectCreateDifficulty(preferred);
                else {
                    this.createDifficulty = null;
                    this.createPoolSize = null;
                    this.createInterval = null;
                }
            }
            if (this.createRoundDurationSec === null) this.createRoundDurationSec = Number(this.state.roundDurationSec ?? 180);
            if (this.createPropGhostSec === null) this.createPropGhostSec = Number(this.state.propGhostSec ?? 3);
        };
        this.create = () => {
            if (!this.canCreate()) return;
            beamjoyStore.send("BJAvalancheCreate", [this.createTrackId, {
                difficulty: this.createDifficulty,
                poolSize: Number(this.createPoolSize),
                releaseInterval: Number(this.createInterval),
                roundDurationSec: Number(this.createRoundDurationSec),
                propGhostSec: Number(this.createPropGhostSec),
            }]);
        };
        this.selectTrack = (value) => {
            if (value !== undefined) this.selectedTrack = value;
            beamjoyStore.send("BJAvalancheSetTrack", [this.state.sessionId, this.selectedTrack]);
        };
        this.setDifficulty = (value) => {
            this.difficulty = value;
            const preset = (this.state.difficulties || {})[value];
            if (preset) [this.poolSize, this.releaseInterval] = [preset.poolSize, preset.intervalSeconds];
        };
        this.savePool = () => beamjoyStore.send("BJAvalancheSetPool", [this.state.sessionId, {
            difficulty: this.difficulty, poolSize: Number(this.poolSize), releaseInterval: Number(this.releaseInterval),
            roundDurationSec: Number(this.roundDurationSec), propGhostSec: Number(this.propGhostSec),
        }]);
        this.join = (id) => beamjoyStore.send("BJAvalancheJoin", [id]);
        this.start = () => beamjoyStore.send("BJAvalancheStart", [this.state.sessionId]);
        this.leave = () => beamjoyStore.send("BJAvalancheLeave", [this.state.sessionId]);
        this.tracks = () => Array.isArray(this.state.availableTracks) ? this.state.availableTracks : [];
        this.countdown = () => {
            if (this.state.phase !== "COUNTDOWN" || !this.state.countdownEndsAt) return null;
            return Math.max(0, Number(this.state.countdownEndsAt) - Number(this.state.serverTime || 0));
        };
        this.preparation = () => this.state.startBarrier || { ready: 0, expected: 0 };
        this.poolAvailability = () => this.state.poolAvailability || null;
        this.freeCapacity = () => {
            const pa = this.poolAvailability();
            return pa && pa.freeCapacity !== null && pa.freeCapacity !== undefined ? pa.freeCapacity : null;
        };
        this.currentPoolUnavailable = () => {
            const pa = this.poolAvailability();
            return !!pa && pa.currentPoolAvailable === false && !!pa.currentPoolReason;
        };
        this.selectedDifficultyAvailability = () => {
            const pa = this.poolAvailability();
            return pa && pa.byDifficulty ? (pa.byDifficulty[this.difficulty] || null) : null;
        };
        this.selectedDifficultyUnavailable = () => {
            const info = this.selectedDifficultyAvailability();
            return !!info && info.available === false && !!info.reason;
        };
        this.preparedProps = () => (this.state.poolPlan || []).filter((item) =>
            item.status === "HELD" || item.status === "RELEASE_COMMAND_APPLIED").length;
        this.$onInit = () => beamjoyStore.send("BJAvalancheStateRequest");
        $scope.$on("$destroy", off);
    },
});
