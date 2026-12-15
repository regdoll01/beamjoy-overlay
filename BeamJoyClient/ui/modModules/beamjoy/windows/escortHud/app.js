// The escort's in-game panel : the round clock, your role (cargo / delivery / interception), the
// cargo's speed warning, an interceptor's distance to the cargo, the overtime countdown and the
// round result. Fed by beamjoy/escortRunner.lua (BJEscortHud).
angular.module("beamjoy").component("bjEscortHud", {
    templateUrl: "/ui/modModules/beamjoy/windows/escortHud/app.html",
    controller: function ($rootScope, $scope, beamjoyStore) {
        this.active = false;
        this.role = null;
        this.state = null;
        this.isCargo = false;
        this.escortElapsedMs = 0;
        this.cargoName = null;
        this.cargoDisplayName = null;
        this.cargoSpeedKmh = 0;
        this.cargoMinSpeed = 0;
        this.cargoSpeedLow = false;
        this.myDistToCargo = null;
        this.overtimeSecondsLeft = null;
        this.roundSecondsLeft = null;
        this.winReason = null;
        this.winner = null;
        this.spectatingCargoName = null;
        this.readyCount = 0;
        this.participantCount = 0;
        this.countdownSecondsLeft = null;

        const off = $rootScope.$on("BJEscortHud", (_, data) => {
            data = data || {};
            this.active = !!data.active;
            if (!this.active) {
                this.overtimeSecondsLeft = null;
                this.winner = null;
                this.winReason = null;
                return;
            }
            this.role = data.role || null;
            this.state = data.state || null;
            this.readyCount = data.readyCount || 0;
            this.participantCount = data.participantCount || 0;
            this.countdownSecondsLeft = data.countdownSecondsLeft ?? null;
            this.isCargo = !!data.isCargo;
            this.escortElapsedMs = data.escortElapsedMs || 0;
            this.cargoName = data.cargoName || null;
            this.cargoDisplayName = data.cargoDisplayName || null;
            this.cargoSpeedKmh = data.cargoSpeedKmh || 0;
            this.cargoMinSpeed = data.cargoMinSpeed || 0;
            this.cargoSpeedLow = !!data.cargoSpeedLow;
            this.myDistToCargo = data.myDistToCargo ?? null;
            this.overtimeSecondsLeft = data.overtimeSecondsLeft ?? null;
            this.roundSecondsLeft = data.roundSecondsLeft ?? null;
            this.winReason = data.winReason ?? null;
            this.winner = data.winner || null;
            // Spectator case : no own role, but we still know which cargo we're watching.
            // escortRunner also ships spectatingCargoName already derived, but the UI keeps its own
            // fallback so an older payload still shows the banner.
            this.spectatingCargoName = data.spectatingCargoName ||
                ((!this.role && this.cargoDisplayName) ? this.cargoDisplayName : null);
        });
        $scope.$on("$destroy", off);

        // The runner only pushes on state changes, so a window opened mid-round would stay blank
        // until the next tick : ask for the current state once.
        this.$onInit = () => beamjoyStore.send("BJEscortHudRequest");

        this.formatTime = (ms) => {
            if (typeof ms !== "number" || ms < 0) return "-";
            const totalSec = Math.floor(ms / 1000);
            return `${Math.floor(totalSec / 60)}:${String(totalSec % 60).padStart(2, "0")}`;
        };
    },
});
