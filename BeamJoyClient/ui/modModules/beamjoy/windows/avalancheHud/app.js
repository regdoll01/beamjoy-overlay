// Compact Avalanche race HUD matching footballHud's visual style.
// Fed strictly by authoritative BJAvalancheState snapshots (snapshotVersion = 1)
// with a display-only $interval for smooth countdown/elapsed rendering.
angular.module("beamjoy").component("bjAvalancheHud", {
    templateUrl: "/ui/modModules/beamjoy/windows/avalancheHud/app.html",
    controller: function ($rootScope, $scope, $interval, beamjoyStore, beamjoyNow) {
        const ACTIVE_PHASES = new Set(["PREPARING", "COUNTDOWN", "ACTIVE", "RESULTS"]);
        const GO_BANNER_MS = 1300;
        const DISPLAY_TICK_MS = 100;
        const KNOWN_REASON_CODES = new Set([
            "network_registration_pending",
            "replacement_slot_pending",
            "prop_pad_unstable",
            "prop_pad_control_pending",
            "prop_sync_pending",
            "participant_hold_pending",
            "start_placement_pending",
            "preparation_timeout",
            "client_rejected_pool",
            "replacement_registration_timeout",
            "replacement_registration_failed",
            "active_pool_prop_deleted",
            "native_vehicle_capacity",
            "native_capacity_unavailable",
            "prop_catalog_unavailable",
            "prop_baseline_unavailable",
            "invalid_pool_settings",
            "round_timeout",
        ]);

        const finiteNumber = (v) => {
            if (v === null || v === undefined || v === "" || typeof v === "boolean") return null;
            const n = Number(v);
            return Number.isFinite(n) ? n : null;
        };
        const nonNegInt = (v) => {
            const n = finiteNumber(v);
            return n !== null && n >= 0 ? Math.floor(n) : 0;
        };
        const safeCode = (v) => (typeof v === "string" && /^[A-Za-z0-9_]+$/.test(v) ? v : null);

        let lastSnapshot = null;
        let lastSessionId = null;
        let lastRound = null;
        let lastPhase = null;
        let clockOffsetSec = 0;
        let countdownEndsAt = null;
        let roundEndsAt = null;
        let phaseStartedAt = null;
        let goUntilMs = 0;
        let tickPromise = null;
        let unloaded = false;
        let destroyed = false;

        const resetDisplay = () => {
            this.visible = false;
            this.phase = null;
            this.trackId = null;
            this.difficulty = null;
            this.propCounts = { planned: 0, registered: 0, ready: 0, released: 0 };
            this.participantReadyCount = 0;
            this.participantTotalCount = 0;
            this.reasonCode = null;
            this.reasonKey = null;
            this.countdownSecondsLeft = null;
            this.countdownPulse = false;
            this.goVisible = false;
            this.elapsedSeconds = null;
            this.remainingSeconds = null;
            this.rank = null;
            this.rankTied = false;
            this.rankedCount = 0;
            this.targetProgress = null;
            this.displayProgress = null;
            this.distanceToFinish = null;
            this.winnerName = null;
            this.winnerTimeSeconds = null;
            this.returnReadyCount = 0;
            this.returnTotalCount = 0;
            this.cleanupPending = false;
            countdownEndsAt = null;
            roundEndsAt = null;
            phaseStartedAt = null;
            goUntilMs = 0;
        };

        const stopTimer = () => {
            if (tickPromise !== null) {
                $interval.cancel(tickPromise);
                tickPromise = null;
            }
        };

        const serverNowSec = () => (Date.now() / 1000) + clockOffsetSec;

        const updateDisplayClock = () => {
            if (destroyed || !this.visible) {
                stopTimer();
                return;
            }
            const nowSec = serverNowSec();
            if (this.phase === "COUNTDOWN") {
                if (countdownEndsAt !== null) {
                    const next = Math.max(0, Math.ceil(countdownEndsAt - nowSec));
                    if (next !== this.countdownSecondsLeft) {
                        this.countdownPulse = !this.countdownPulse;
                    }
                    this.countdownSecondsLeft = next;
                } else {
                    this.countdownSecondsLeft = null;
                }
                this.goVisible = false;
                this.elapsedSeconds = null;
                this.remainingSeconds = null;
            } else if (this.phase === "ACTIVE") {
                this.countdownSecondsLeft = null;
                this.goVisible = goUntilMs > Date.now();
                this.elapsedSeconds = phaseStartedAt !== null
                    ? Math.max(0, Math.floor(nowSec - phaseStartedAt))
                    : null;
                this.remainingSeconds = roundEndsAt !== null
                    ? Math.max(0, Math.ceil(roundEndsAt - nowSec)) : null;
                if (this.targetProgress === null) {
                    this.displayProgress = null;
                } else if (this.displayProgress === null || Math.abs(this.targetProgress - this.displayProgress) > 0.35) {
                    this.displayProgress = this.targetProgress;
                } else {
                    this.displayProgress += (this.targetProgress - this.displayProgress) * 0.35;
                }
            } else {
                this.countdownSecondsLeft = null;
                this.goVisible = false;
                this.elapsedSeconds = null;
                this.remainingSeconds = null;
                stopTimer();
            }
        };

        const ensureTimer = () => {
            if (destroyed || !this.visible) {
                stopTimer();
                return;
            }
            if (this.phase === "COUNTDOWN" || this.phase === "ACTIVE") {
                if (tickPromise === null) {
                    tickPromise = $interval(updateDisplayClock, DISPLAY_TICK_MS);
                }
            } else {
                stopTimer();
            }
        };

        const findSelf = (snapshot) => {
            const me = beamjoyStore.players && beamjoyStore.players.self;
            if (!me || !snapshot || !Array.isArray(snapshot.participants)) return null;
            const meID = me.playerID;
            const meName = me.playerName || me.name;
            return snapshot.participants.find((p) =>
                (meID != null && p.playerID != null && String(p.playerID) === String(meID)) ||
                (typeof meName === "string" && meName.length > 0 && typeof p.playerName === "string" && p.playerName === meName)
            ) || null;
        };

        const resolveReason = (snapshot) => {
            const raw = safeCode(snapshot.runtimeErrorCode) || safeCode(snapshot.errorCode) || safeCode(snapshot.statusReason);
            if (!raw) return { code: null, key: null };
            if (KNOWN_REASON_CODES.has(raw)) {
                return { code: raw, key: `beamjoy.window.avalancheHud.reason.${raw}` };
            }
            return { code: raw, key: null };
        };

        const applySnapshot = (snapshot) => {
            if (destroyed) return;
            lastSnapshot = snapshot || null;
            if (unloaded || !snapshot || !snapshot.sessionId || !ACTIVE_PHASES.has(snapshot.phase)) {
                lastSessionId = null;
                lastRound = null;
                lastPhase = null;
                resetDisplay();
                stopTimer();
                return;
            }
            const self = findSelf(snapshot);
            if (!self) {
                lastSessionId = null;
                lastRound = null;
                lastPhase = null;
                resetDisplay();
                stopTimer();
                return;
            }

            const sameRound = snapshot.sessionId === lastSessionId && (snapshot.round || 0) === lastRound;
            if (sameRound && lastPhase === "COUNTDOWN" && snapshot.phase === "ACTIVE") {
                goUntilMs = Date.now() + GO_BANNER_MS;
            } else if (snapshot.phase !== "ACTIVE" || !sameRound) {
                goUntilMs = 0;
            }
            lastSessionId = snapshot.sessionId;
            lastRound = snapshot.round || 0;
            lastPhase = snapshot.phase;

            const srvTime = finiteNumber(snapshot.serverTime);
            if (srvTime !== null) {
                clockOffsetSec = srvTime - (Date.now() / 1000);
            }
            countdownEndsAt = snapshot.phase === "COUNTDOWN" ? finiteNumber(snapshot.countdownEndsAt) : null;
            roundEndsAt = snapshot.phase === "ACTIVE" ? finiteNumber(snapshot.roundEndsAt) : null;
            phaseStartedAt = finiteNumber(snapshot.phaseStartedAt);

            this.visible = true;
            this.phase = snapshot.phase;
            this.trackId = snapshot.trackId || null;
            this.difficulty = snapshot.difficulty || null;

            const counts = snapshot.propCounts && typeof snapshot.propCounts === "object" ? snapshot.propCounts : {};
            this.propCounts = {
                planned: nonNegInt(counts.planned),
                registered: nonNegInt(counts.registered),
                ready: nonNegInt(counts.ready),
                released: nonNegInt(counts.released),
            };
            this.participantReadyCount = nonNegInt(snapshot.participantReadyCount);
            this.participantTotalCount = snapshot.participantTotalCount != null
                ? nonNegInt(snapshot.participantTotalCount)
                : snapshot.participants.length;

            const reason = resolveReason(snapshot);
            this.reasonCode = reason.code;
            this.reasonKey = reason.key;

            const rankNum = finiteNumber(self.rank);
            this.rank = rankNum !== null && rankNum >= 1 ? Math.floor(rankNum) : null;
            this.rankTied = this.rank !== null && self.tied === true;
            this.rankedCount = nonNegInt(snapshot.rankedCount);

            const localProg = snapshot.localProgress && typeof snapshot.localProgress === "object"
                ? snapshot.localProgress : null;
            const progRaw = localProg ? finiteNumber(localProg.progress) : finiteNumber(self.progress);
            const distRaw = localProg ? finiteNumber(localProg.distanceToFinish) : finiteNumber(self.distanceToFinish);
            this.targetProgress = progRaw !== null && progRaw >= 0 && progRaw <= 1 ? progRaw : null;
            this.distanceToFinish = distRaw !== null && distRaw >= 0 ? distRaw : null;
            if (this.phase !== "ACTIVE" || !sameRound) {
                this.displayProgress = this.targetProgress;
            }

            this.winnerName = snapshot.winner && typeof snapshot.winner.playerName === "string"
                ? snapshot.winner.playerName : null;
            const winMs = finiteNumber(snapshot.winnerTimeMs);
            this.winnerTimeSeconds = winMs !== null && winMs >= 0 ? (winMs / 1000) : null;
            this.returnReadyCount = nonNegInt(snapshot.returnReadyCount);
            this.returnTotalCount = snapshot.returnTotalCount != null
                ? nonNegInt(snapshot.returnTotalCount)
                : (snapshot.phase === "RESULTS" ? snapshot.participants.length : 0);
            this.cleanupPending = snapshot.cleanupPending === true;

            updateDisplayClock();
            ensureTimer();
        };

        resetDisplay();

        const offState = $rootScope.$on("BJAvalancheState", (_, snapshot) => {
            if (unloaded) return;
            applySnapshot(snapshot);
        });
        const offSelf = $rootScope.$on("BJUpdateSelf", () => {
            applySnapshot(lastSnapshot);
        });
        const offUnload = $rootScope.$on("BJUnload", () => {
            unloaded = true;
            lastSnapshot = null;
            lastSessionId = null;
            lastRound = null;
            lastPhase = null;
            resetDisplay();
            stopTimer();
        });

        $scope.$on("$destroy", () => {
            destroyed = true;
            offState();
            offSelf();
            offUnload();
            stopTimer();
        });

        this.$onInit = () => {
            unloaded = false;
            if (beamjoyNow && beamjoyNow.avalanche) {
                applySnapshot(beamjoyNow.avalanche);
            }
            if (beamjoyNow && typeof beamjoyNow.requestAvalancheState === "function") {
                beamjoyNow.requestAvalancheState();
            } else {
                beamjoyStore.send("BJAvalancheStateRequest");
            }
        };

        this.formatTime = (seconds) => {
            const total = finiteNumber(seconds);
            if (total === null || total < 0) return "—";
            const whole = Math.floor(total);
            return `${Math.floor(whole / 60)}:${String(whole % 60).padStart(2, "0")}`;
        };

        this.progressPercent = () => {
            const value = finiteNumber(this.displayProgress);
            if (value === null) return null;
            return Math.max(0, Math.min(100, Math.round(value * 100)));
        };

        this.progressWidthStyle = () => {
            const pct = this.progressPercent();
            return { width: `${pct !== null ? pct : 0}%` };
        };

        this.rankLabel = () => {
            if (this.rank === null) return "—";
            return `#${this.rank}`;
        };

        this.distanceLabel = () => {
            const d = finiteNumber(this.distanceToFinish);
            return d !== null ? Math.round(d) : null;
        };
    },
});
