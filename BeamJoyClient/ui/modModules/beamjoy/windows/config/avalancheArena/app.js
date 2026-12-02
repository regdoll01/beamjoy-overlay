angular.module("beamjoy").component("bjConfigAvalancheArena", {
    templateUrl: "/ui/modModules/beamjoy/windows/config/avalancheArena/app.html",
    controller: function ($rootScope, $scope, beamjoyStore) {
        this.config = { enabled: true, countdownSeconds: 5, tracks: ["Bumps", "Straight Up"] };
        this.tracks = [];
        this.map = "";
        this.saved = true;
        const offConfig = $rootScope.$on("BJAvalancheConfig", (_, data) => {
            if (!data) return;
            this.config = angular.copy(data.settings || this.config);
            this.tracks = data.tracks || [];
            this.map = data.map || "";
            this.saved = true;
        });
        const offSaved = $rootScope.$on("BJAvalancheConfigSaved", (_, ok) => {
            if (ok) this.saved = true;
        });
        this.hasTrack = (id) => this.config.tracks.includes(id);
        this.toggleTrack = (id) => {
            const tracks = this.config.tracks.slice();
            this.config.tracks = tracks.includes(id) ? tracks.filter((x) => x !== id) : tracks.concat(id);
            this.saved = false;
        };
        this.save = () => {
            if (!this.config.tracks.length) return;
            beamjoyStore.send("BJAvalancheConfigSave", [this.config]);
        };
        this.$onInit = () => beamjoyStore.send("BJAvalancheConfigRequest");
        $scope.$on("$destroy", () => { offConfig(); offSaved(); });
    },
});
