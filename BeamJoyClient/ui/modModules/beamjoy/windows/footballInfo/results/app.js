angular.module("beamjoy").component("bjFootballInfoResults", {
    templateUrl: "/ui/modModules/beamjoy/windows/footballInfo/results/app.html",
    controller: function ($rootScope, $scope, beamjoyFootballResults, beamjoyStore) {
        this.result = null;
        const refresh = () => { this.result = beamjoyFootballResults.get(); };
        const off = $rootScope.$on("BJFootballResultsUpdated", refresh);
        $scope.$on("$destroy", off);
        this.$onInit = () => {
            refresh();
            if (!this.result) beamjoyStore.send("BJFootballSessionStatusRequest");
        };
        this.team = (n) => `beamjoy.window.main.tabs.football.team.${n}`;
        this.winner = () => this.result && this.result.winner === "draw"
            ? "beamjoy.window.main.tabs.football.winner.draw"
            : `beamjoy.window.main.tabs.football.winner.${this.result && this.result.winner}`;
        this.reason = () => `beamjoy.window.main.tabs.football.reason.${this.result && this.result.winReason}`;
        this.playersFor = (team) => this.result ? this.result.players.filter((p) => p.team === team) : [];
    },
});
