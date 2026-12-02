// The escort's big centre-screen numbers : the pre-round countdown (waiting for vehicles / 10..1 /
// GO), the short post-finish winner popup and the per-respawn freeze timer, all multiplexed on
// BJEscortCountdown by beamjoy/escortRunner.lua.
angular.module("beamjoy").component("bjEscortCountdown", {
    templateUrl: "/ui/modModules/beamjoy/windows/escortCountdown/app.html",
    controller: function ($rootScope, $scope, beamjoyStore) {
        this.active = false;
        this.seconds = null;
        this.waiting = false;
        this.choosingOwn = false;
        this.finished = false;
        this.winner = null;
        this.respawn = false;

        const off = $rootScope.$on("BJEscortCountdown", (_, data) => {
            data = data || {};
            this.active = !!data.active;
            if (!this.active) {
                this.waiting = false;
                this.choosingOwn = false;
                this.finished = false;
                this.respawn = false;
                this.seconds = null;
                this.winner = null;
                return;
            }
            // The runner multiplexes three different overlays on this single event : the pre-round
            // countdown (waiting-for-vehicles / 10..1 / GO), the short post-finish "who won"
            // popup, and the per-respawn freeze timer. "mode = respawn" is the only tagged one.
            this.respawn = data.mode === "respawn";
            this.finished = !!data.finished;
            if (this.finished) {
                this.waiting = false;
                this.choosingOwn = false;
                this.winner = data.winner || null;
                return;
            }
            this.waiting = !!data.waiting;
            this.choosingOwn = !!data.choosingOwn;
            this.seconds = (this.waiting || this.choosingOwn) ? null : data.seconds;
        });
        $scope.$on("$destroy", off);

        // The runner only pushes on state changes, so a window opened mid-countdown would stay
        // blank until the next tick : ask for the current state once (no-op outside COUNTDOWN).
        this.$onInit = () => beamjoyStore.send("BJEscortCountdownRequest");
    },
});
