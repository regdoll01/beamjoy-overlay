// Escort HUD renders runner snapshots without a second game clock.
angular.module("beamjoy").component("bjEscortHud", {
    templateUrl: "/ui/modModules/beamjoy/windows/escortHud/app.html",
    controller: function ($rootScope, $scope, beamjoyStore) {
        const PHASES = new Set(["LOBBY", "COUNTDOWN", "ESCORT", "FINISHED"]);
        const ROLES = new Set(["cargo", "delivery", "interception"]);
        const WINNERS = new Set(["delivery", "interception"]);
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
        let unloaded = false;
        let destroyed = false;
        const reset = () => Object.assign(this, {
            active: false, state: null, id: null, role: null, isCargo: false, eliminated: false,
            readyCount: 0, participantCount: 0, countdownSecondsLeft: null,
            escortElapsedMs: null, roundSecondsLeft: null, overtimeSecondsLeft: null,
            cargoName: null, cargoDisplayName: null, spectatingCargoName: null,
            cargoSpeedKmh: null, cargoMinSpeed: null, cargoSpeedLow: false,
            myDistToCargo: null, winner: null, winReason: null, winReasonKey: null,
            phaseAnimToken: 0, countdownPulseToken: 0, resultPopToken: 0,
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
            const role = ROLES.has(data.role) ? data.role : null;
            const winner = WINNERS.has(data.winner) ? data.winner : null;
            const reason = label(data.winReason);
            const sameSession = priorId === (data.id || null);
            this.active = true;
            this.state = data.state;
            this.id = data.id || null;
            this.role = role;
            this.isCargo = role === "cargo";
            this.eliminated = data.state === "ESCORT" && role !== null && data.eliminated === true;
            this.readyCount = count(data.readyCount);
            this.participantCount = count(data.participantCount);
            this.countdownSecondsLeft = finiteNumber(data.countdownSecondsLeft);
            this.escortElapsedMs = finiteNumber(data.escortElapsedMs);
            this.roundSecondsLeft = finiteNumber(data.roundSecondsLeft);
            this.overtimeSecondsLeft = finiteNumber(data.overtimeSecondsLeft);
            this.cargoName = label(data.cargoName);
            this.cargoDisplayName = label(data.cargoDisplayName);
            this.spectatingCargoName = label(data.spectatingCargoName) ||
                (!role ? this.cargoDisplayName : null);
            this.cargoSpeedKmh = finiteNumber(data.cargoSpeedKmh);
            this.cargoMinSpeed = finiteNumber(data.cargoMinSpeed);
            this.cargoSpeedLow = data.cargoSpeedLow === true;
            this.myDistToCargo = finiteNumber(data.myDistToCargo);
            this.winner = winner;
            this.winReason = reason;
            this.winReasonKey = REASONS.has(reason)
                ? "beamjoy.window.main.tabs.escort.reason." + reason : null;
            if (!sameSession || priorState !== this.state) this.phaseAnimToken++;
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
