// Confirmed Avalanche finishes only. The server owns identity, track and elapsed time.
angular.module("beamjoy").component("bjAvalancheLeaderboard", {
    templateUrl: "/ui/modModules/beamjoy/windows/avalancheLeaderboard/app.html",
    controller: function ($rootScope, $scope, $interval, $filter, beamjoyStore) {
        const translate = $filter("translate");
        this.board = null;
        this.page = 1;
        this.sort = "finishes";
        this.trackId = "";
        this.tracks = [];
        this.loading = false;
        let lastAsk = 0;
        let unloaded = false;
        const ask = () => {
            if (unloaded) return;
            this.loading = true;
            lastAsk = Date.now();
            beamjoyStore.send("BJAvalancheLeaderboardRequest", [this.page, this.sort, this.trackId]);
        };
        this.setSort = (sort) => {
            if (!["finishes", "bestTime"].includes(sort) || sort === this.sort) return;
            this.sort = sort;
            this.page = 1;
            this.board = null;
            ask();
        };
        this.setTrack = () => {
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
        this.sortLabel = (sort) => translate(`beamjoy.leaderboard.avalanche.${sort}`);
        this.timeLabel = (ms) => {
            if (!Number.isFinite(ms)) return "—";
            const seconds = Math.floor(ms / 1000);
            return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}.${String(ms % 1000).padStart(3, "0")}`;
        };
        const off = $rootScope.$on("BJAvalancheLeaderboard", (_, data) => {
            if (unloaded || !data || data.page !== this.page || data.sort !== this.sort ||
                (data.trackId || "") !== this.trackId || !Array.isArray(data.rows)) return;
            this.board = data;
            if (Array.isArray(data.availableTracks)) this.tracks = data.availableTracks;
            this.loading = false;
        });
        const offUnload = $rootScope.$on("BJUnload", () => { unloaded = true; this.loading = false; });
        this.$onInit = ask;
        const refresh = $interval(() => {
            if (this.loading && Date.now() - lastAsk >= 2000) ask();
        }, 2000);
        $scope.$on("$destroy", () => {
            unloaded = true;
            off();
            offUnload();
            $interval.cancel(refresh);
        });
    },
});
