// Completed Escort rounds only. Account identifiers never leave the server.
angular.module("beamjoy").component("bjEscortLeaderboard", {
    templateUrl: "/ui/modModules/beamjoy/windows/escortLeaderboard/app.html",
    controller: function ($rootScope, $scope, $interval, $filter, beamjoyStore) {
        const translate = $filter("translate");
        this.board = null;
        this.page = 1;
        this.sort = "wins";
        this.loading = false;
        let lastAsk = 0;
        const ask = () => {
            this.loading = true;
            lastAsk = Date.now();
            beamjoyStore.send("BJEscortLeaderboardRequest", [this.page, this.sort]);
        };
        this.setSort = (sort) => {
            if (!["wins", "games", "rate"].includes(sort) || sort === this.sort) return;
            this.sort = sort;
            this.page = 1;
            this.board = null;
            ask();
        };
        this.go = (page) => {
            const pages = this.board ? this.board.pages : 1000;
            if (!Number.isInteger(page) || page < 1 || page > pages || page === this.page) return;
            this.page = page;
            this.board = null;
            ask();
        };
        this.sortLabel = (sort) => translate(`beamjoy.leaderboard.escort.sort.${sort}`);
        this.rateLabel = (rate) => rate === null || rate === undefined ? "—" : `${Math.round(rate * 100)}%`;
        const off = $rootScope.$on("BJEscortLeaderboard", (_, data) => {
            if (!data || data.page !== this.page || data.sort !== this.sort || !Array.isArray(data.rows)) return;
            this.board = data;
            this.loading = false;
        });
        this.$onInit = ask;
        const refresh = $interval(() => {
            if (this.loading && Date.now() - lastAsk >= 2000) ask();
        }, 2000);
        $scope.$on("$destroy", () => {
            off();
            $interval.cancel(refresh);
        });
    },
});
