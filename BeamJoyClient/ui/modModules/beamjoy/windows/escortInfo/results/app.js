// The escort's results panel, the info-panel framework's counterpart to derbyInfo/results : an
// escort round has no standings to show (two teams, one cargo), so it only reports which team won
// and the reason the round ended. Fed by beamjoy/escortRunner.lua (BJEscortInfo), the same
// request/push pair derbyInfo/results uses (BJEscortInfoRequest).
angular.module("beamjoy").component("bjEscortInfoResults", {
    templateUrl: "/ui/modModules/beamjoy/windows/escortInfo/results/app.html",
    controller: function ($rootScope, $scope, $filter, beamjoyStore) {
        const translate = $filter("translate");
        this.active = false;
        this.finished = false;
        this.title = null;
        this.winner = null;
        this.winReason = null;

        const off = $rootScope.$on("BJEscortInfo", (_, data) => {
            data = data || {};
            this.active = !!data.active;
            if (!this.active) return;
            this.finished = data.state === "FINISHED";
            this.title = data.title || null;
            this.winner = data.winner || null;
            this.winReason = data.winReason || null;
        });
        $scope.$on("$destroy", off);
        // the panel is opened from the results notice, i.e. once the round is over : the runner keeps
        // its last payload even after the server removed the session, so asking once is enough
        this.$onInit = () => beamjoyStore.send("BJEscortInfoRequest");

        // the winner is a TEAM (delivery / interception), never a player : the same translated role
        // label the HUD and the Activities tab use
        this.winnerLabel = () => this.winner
            ? translate(`beamjoy.window.escortHud.role.${this.winner}`)
            : translate("beamjoy.window.main.tabs.escort.results.noWinner");
        this.reasonLabel = () => this.winReason
            ? translate(`beamjoy.window.main.tabs.escort.reason.${this.winReason}`) : "";
    },
});
