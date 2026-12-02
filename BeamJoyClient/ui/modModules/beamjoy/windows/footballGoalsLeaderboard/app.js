// Football's global all-time board. Server supplies ranked, bounded pages; the browser never
// receives BeamMP account IDs, and guests can read the board without acquiring a personal row.
angular.module("beamjoy").component("bjFootballGoalsLeaderboard", {
    templateUrl: "/ui/modModules/beamjoy/windows/footballGoalsLeaderboard/app.html",
    controller: function ($rootScope, $scope, $interval, $filter, beamjoyStore) {
        const translate = $filter("translate");
        this.board = null;
        this.page = 1;
        this.sort = "goals";
        this.loading = false;
        // The project translate filter returns locale strings but does not interpolate named
        // placeholders in a template binding. Select the locale's normal plural form, then replace
        // the placeholder explicitly (same pattern used by Derby and other BeamJoy panels).
        this.driversLabel = (count) => {
            count = Math.max(0, Math.floor(Number(count) || 0));
            const ru = translate("beamjoy.locale.code") === "ru";
            const mod10 = count % 10, mod100 = count % 100;
            const form = ru
                ? (mod10 === 1 && mod100 !== 11 ? "one" :
                    (mod10 >= 2 && mod10 <= 4 && (mod100 < 12 || mod100 > 14) ? "few" : "many"))
                : (count === 1 ? "one" : "many");
            return translate(`beamjoy.leaderboard.drivers.${form}`).replace("{n}", count);
        };
        let lastAsk = 0;
        const ask = () => {
            this.loading = true;
            lastAsk = Date.now();
            beamjoyStore.send("BJFootballGoalsLeaderboardRequest", [this.page, this.sort]);
        };
        this.go = (page) => {
            const total = this.board ? Math.min(1000, this.board.pages) : 1000;
            if (!Number.isInteger(page) || page < 1 || page > total || page === this.page) return;
            this.page = page;
            this.board = null;
            ask();
        };
        this.setSort = (sort) => {
            if (!["goals", "wins", "games", "rate"].includes(sort) || sort === this.sort) return;
            this.sort = sort;
            this.page = 1;
            this.board = null;
            ask();
        };
        const off = $rootScope.$on("BJFootballGoalsLeaderboard", (_, data) => {
            if (!data || data.page !== this.page || data.sort !== this.sort || !Array.isArray(data.rows)) return;
            this.board = data;
            this.loading = false;
        });
        this.$onInit = () => ask();
        const refresh = $interval(() => {
            // A fast page switch may be rate-limited server-side; retry rather than leaving
            // the loading state stuck until the section is reopened.
            if (Date.now() - lastAsk >= (this.loading ? 2000 : 15000)) ask();
        }, 2000);
        $scope.$on("$destroy", () => {
            off();
            $interval.cancel(refresh);
        });
    },
});
