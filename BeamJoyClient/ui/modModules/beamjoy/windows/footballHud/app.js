// Compact football match HUD, fed by beamjoy/footballRunner.lua.
angular.module("beamjoy").component("bjFootballHud", {
    templateUrl: "/ui/modModules/beamjoy/windows/footballHud/app.html",
    controller: function ($rootScope, $scope, beamjoyStore) {
        this.data = { active: false };

        const off = $rootScope.$on("BJFootballHud", (_, data) => {
            this.data = data || { active: false };
        });
        $scope.$on("$destroy", off);

        this.$onInit = () => beamjoyStore.send("BJFootballHudRequest");
        this.formatTime = (seconds) => {
            const total = Math.max(0, Math.floor(Number(seconds) || 0));
            return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, "0")}`;
        };
    },
});
