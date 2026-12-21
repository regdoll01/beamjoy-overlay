// Escort HUD renders runner snapshots without a second game clock.
angular.module("beamjoy").component("bjEscortHud", {
    templateUrl: "/ui/modModules/beamjoy/windows/escortHud/app.html",
    controller: function ($rootScope, $scope, beamjoyStore) {
        const PHASES = new Set(["LOBBY", "COUNTDOWN", "ESCORT", "FINISHED"]);
        const ROLES = new Set(["cargo", "delivery", "interception"]);
        const WINNERS = new Set(["delivery", "interception"]);
        const WIN_CONDITIONS = new Set(["timed", "route"]);
        const REASONS = new Set([
            "cargoDestroyed", "cargoLeft", "cargoSurvived", "debug", "delivered",
            "deliveredOvertime", "deliveryWipedOut", "interceptionWipedOut", "speedTimeout",
        ]);
        const finiteNumber = (value) => {
            if (value === null || value === undefined || value === "" || typeof value === "boolean") return null;
            const number = Number(value);
            return Number.isFinite(number) && number >= 0 ? number : null;
        };
        const count = (value) => {
            const number = finiteNumber(value);
            return number === null ? 0 : Math.floor(number);
        };
        const label = (value) => typeof value === "string" && value.length ? value : null;
        const speedBarMetrics = (speedKmh, minSpeed, speedLow) => {
            if (minSpeed === null || minSpeed <= 0) {
                return { percent: null, state: null, style: null };
            }
            const current = speedKmh === null ? 0 : speedKmh;
            const percent = Math.min(100, Math.max(0, Math.round((current / (minSpeed * 2)) * 100)));
            let state = "ok";
            if (speedLow || current < minSpeed) state = "low";
            else if (current < minSpeed * 1.3) state = "caution";
            return { percent, state, style: { width: percent + "%" } };
        };
        const computeOutcome = (state, playerTeam, winner) => {
            if (state !== "FINISHED" || !playerTeam || !winner) return null;
            return playerTeam === winner ? "victory" : "defeat";
        };
        const computeCardTone = (s) => {
            if (s.state === "FINISHED") {
                if (s.outcome === "victory") return "tone-victory";
                if (s.outcome === "defeat") return "tone-defeat";
                return "tone-neutral";
            }
            if (s.state === "ESCORT") {
                if (s.cargoDetonated || s.eliminated || (s.isCargo && s.cargoSpeedLow)) {
                    return "tone-warning";
                }
                if (s.overtimeSecondsLeft !== null) return "tone-overtime";
            }
            if (s.role === "cargo") return "tone-cargo";
            if (s.role === "delivery") return "tone-delivery";
            if (s.role === "interception") return "tone-interception";
            return "tone-neutral";
        };
        const computeHint = (s) => {
            const base = "beamjoy.window.escortHud.hint.";
            if (s.state === "LOBBY") {
                if (s.role === "cargo") return { key: base + "lobby.cargo", params: null, tone: "cargo" };
                if (s.role === "delivery") return { key: base + "lobby.delivery", params: null, tone: "delivery" };
                if (s.role === "interception") return { key: base + "lobby.interception", params: null, tone: "interception" };
                return { key: base + "lobby.waiting", params: null, tone: "neutral" };
            }
            if (s.state === "COUNTDOWN") {
                if (s.role === "cargo") {
                    if (s.cargoMinSpeed !== null) {
                        return { key: base + "countdown.cargoMinSpeed", params: { minSpeed: s.cargoMinSpeed }, tone: "cargo" };
                    }
                    return { key: base + "countdown.cargo", params: null, tone: "cargo" };
                }
                if (s.role === "delivery") {
                    if (s.winCondition === "route") return { key: base + "countdown.deliveryRoute", params: null, tone: "delivery" };
                    if (s.winCondition === "timed") return { key: base + "countdown.deliveryTimed", params: null, tone: "delivery" };
                    return { key: base + "countdown.delivery", params: null, tone: "delivery" };
                }
                if (s.role === "interception") return { key: base + "countdown.interception", params: null, tone: "interception" };
                return { key: base + "countdown.spectator", params: null, tone: "neutral" };
            }
            if (s.state !== "ESCORT") return { key: null, params: null, tone: "neutral" };
            if (s.cargoDetonated) return { key: null, params: null, tone: "danger" };
            if (s.eliminated) return { key: base + "escort.eliminated", params: null, tone: "danger" };
            if (s.isCargo && s.cargoSpeedLow) {
                if (s.cargoMinSpeed !== null) {
                    return { key: base + "escort.cargoSpeedLow", params: { minSpeed: s.cargoMinSpeed }, tone: "danger" };
                }
                return { key: base + "escort.cargoSpeedLowNoMin", params: null, tone: "danger" };
            }
            if (s.overtimeSecondsLeft !== null) {
                if (s.playerTeam === "delivery") return { key: base + "escort.overtimeDelivery", params: null, tone: "overtime" };
                if (s.playerTeam === "interception") return { key: base + "escort.overtimeInterception", params: null, tone: "overtime" };
                return { key: base + "escort.overtimeSpectator", params: null, tone: "overtime" };
            }
            const isRoute = s.winCondition === "route";
            if (s.isCargo) {
                if (isRoute && s.cargoMinSpeed !== null) {
                    return { key: base + "escort.cargoRouteMinSpeed", params: { minSpeed: s.cargoMinSpeed }, tone: "cargo" };
                }
                if (isRoute) return { key: base + "escort.cargoRoute", params: null, tone: "cargo" };
                if (s.cargoMinSpeed !== null) {
                    return { key: base + "escort.cargoMinSpeed", params: { minSpeed: s.cargoMinSpeed }, tone: "cargo" };
                }
                return { key: base + "escort.cargo", params: null, tone: "cargo" };
            }
            if (s.role === "delivery") {
                if (isRoute) {
                    return s.cargoDisplayName
                        ? { key: base + "escort.deliveryRouteTarget", params: { name: s.cargoDisplayName }, tone: "delivery" }
                        : { key: base + "escort.deliveryRoute", params: null, tone: "delivery" };
                }
                return s.cargoDisplayName
                    ? { key: base + "escort.deliveryTarget", params: { name: s.cargoDisplayName }, tone: "delivery" }
                    : { key: base + "escort.delivery", params: null, tone: "delivery" };
            }
            if (s.role === "interception") {
                return s.cargoDisplayName
                    ? { key: base + "escort.interceptionTarget", params: { name: s.cargoDisplayName }, tone: "interception" }
                    : { key: base + "escort.interception", params: null, tone: "interception" };
            }
            return s.spectatingCargoName
                ? { key: base + "escort.spectatorTarget", params: { name: s.spectatingCargoName }, tone: "spectator" }
                : { key: base + "escort.spectator", params: null, tone: "spectator" };
        };
        let unloaded = false;
        let destroyed = false;
        const reset = () => Object.assign(this, {
            active: false, state: null, id: null, role: null, playerTeam: null, isCargo: false,
            eliminated: false, cargoDetonated: false, winCondition: null,
            readyCount: 0, participantCount: 0, countdownSecondsLeft: null,
            countdownWaiting: false, countdownChoosingOwn: false, respawnSecondsLeft: null,
            escortElapsedMs: null, roundSecondsLeft: null, overtimeSecondsLeft: null,
            cargoName: null, cargoDisplayName: null, spectatingCargoName: null,
            cargoSpeedKmh: null, cargoMinSpeed: null, cargoSpeedLow: false,
            speedBarPercent: null, speedBarState: null, speedBarStyle: null,
            myDistToCargo: null, winner: null, winReason: null, winReasonKey: null,
            outcome: null, cardTone: "tone-neutral",
            hintKey: null, hintParams: null, hintTone: "neutral",
            phaseAnimToken: 0, countdownPulseToken: 0, resultPopToken: 0, hintAnimToken: 0,
        });
        const apply = (data) => {
            if (unloaded || destroyed) return;
            if (!data || data.active !== true || !PHASES.has(data.state)) {
                reset();
                return;
            }
            const priorState = this.state;
            const priorId = this.id;
            const priorCountdown = this.countdownSecondsLeft;
            const priorWinner = this.winner;
            const priorHintKey = this.hintKey;
            const role = ROLES.has(data.role) ? data.role : null;
            const winner = WINNERS.has(data.winner) ? data.winner : null;
            const playerTeam = role === "cargo" ? "delivery" : (role || (WINNERS.has(data.team) ? data.team : null));
            const reason = label(data.winReason);
            const sameSession = priorId === (data.id || null);
            const cargoName = label(data.cargoName);
            const cargoDisplayName = label(data.cargoDisplayName) || cargoName;
            const spectatingCargoName = label(data.spectatingCargoName) || (!role ? cargoDisplayName : null);
            const cargoSpeedKmh = finiteNumber(data.cargoSpeedKmh);
            const cargoMinSpeed = finiteNumber(data.cargoMinSpeed);
            const cargoSpeedLow = data.cargoSpeedLow === true;
            const cargoDetonated = data.cargoDetonated === true && (data.state === "ESCORT" || data.state === "FINISHED");
            const eliminated = data.state === "ESCORT" && role !== null && data.eliminated === true;
            const winCondition = WIN_CONDITIONS.has(data.winCondition) ? data.winCondition : null;
            const overtimeSecondsLeft = finiteNumber(data.overtimeSecondsLeft);
            const bar = speedBarMetrics(cargoSpeedKmh, cargoMinSpeed, cargoSpeedLow);
            const outcome = computeOutcome(data.state, playerTeam, winner);

            this.active = true;
            this.state = data.state;
            this.id = data.id || null;
            this.role = role;
            this.playerTeam = playerTeam;
            this.isCargo = role === "cargo";
            this.eliminated = eliminated;
            this.cargoDetonated = cargoDetonated;
            this.winCondition = winCondition;
            this.readyCount = count(data.readyCount);
            this.participantCount = count(data.participantCount);
            this.countdownSecondsLeft = finiteNumber(data.countdownSecondsLeft);
            this.countdownWaiting = data.state === "COUNTDOWN" && data.countdownWaiting === true;
            this.countdownChoosingOwn = data.state === "COUNTDOWN" && data.countdownChoosingOwn === true;
            this.respawnSecondsLeft = data.state === "ESCORT" ? finiteNumber(data.respawnSecondsLeft) : null;
            this.escortElapsedMs = finiteNumber(data.escortElapsedMs);
            this.roundSecondsLeft = finiteNumber(data.roundSecondsLeft);
            this.overtimeSecondsLeft = overtimeSecondsLeft;
            this.cargoName = cargoName;
            this.cargoDisplayName = cargoDisplayName;
            this.spectatingCargoName = spectatingCargoName;
            this.cargoSpeedKmh = cargoSpeedKmh;
            this.cargoMinSpeed = cargoMinSpeed;
            this.cargoSpeedLow = cargoSpeedLow;
            this.speedBarPercent = bar.percent;
            this.speedBarState = bar.state;
            this.speedBarStyle = bar.style;
            this.myDistToCargo = finiteNumber(data.myDistToCargo);
            this.winner = winner;
            this.winReason = reason;
            this.winReasonKey = REASONS.has(reason)
                ? "beamjoy.window.main.tabs.escort.reason." + reason : null;
            this.outcome = outcome;
            this.cardTone = computeCardTone(this);

            const hint = computeHint(this);
            this.hintKey = hint.key;
            this.hintParams = hint.params;
            this.hintTone = hint.tone;

            if (!sameSession || priorState !== this.state) this.phaseAnimToken++;
            if (priorHintKey !== this.hintKey || !sameSession) this.hintAnimToken++;
            if (this.state === "COUNTDOWN" &&
                (priorState !== "COUNTDOWN" || priorCountdown !== this.countdownSecondsLeft)) {
                this.countdownPulseToken++;
            }
            if (this.state === "FINISHED" &&
                (!sameSession || priorState !== "FINISHED" || priorWinner !== winner)) {
                this.resultPopToken++;
            }
        };
        reset();
        const offHud = $rootScope.$on("BJEscortHud", (_, data) => apply(data));
        const offUnload = $rootScope.$on("BJUnload", () => {
            unloaded = true;
            reset();
        });
        $scope.$on("$destroy", () => {
            destroyed = true;
            offHud();
            offUnload();
        });
        this.$onInit = () => {
            unloaded = false;
            beamjoyStore.send("BJEscortHudRequest");
        };
        this.formatTime = (ms) => {
            const value = finiteNumber(ms);
            if (value === null) return "—";
            const seconds = Math.floor(value / 1000);
            return Math.floor(seconds / 60) + ":" + String(seconds % 60).padStart(2, "0");
        };
    },
});
