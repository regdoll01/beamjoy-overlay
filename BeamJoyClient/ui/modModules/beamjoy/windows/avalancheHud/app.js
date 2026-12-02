angular.module("beamjoy").component("bjAvalancheHud", {
    templateUrl: "/ui/modModules/beamjoy/windows/avalancheHud/app.html",
    controller: function (beamjoyNow) {
        // The Now service owns the durable server snapshot and projects it onto this client.
        // Reading that cache also covers a push that arrived before this HUD mounted.
        this.state = () => beamjoyNow.avalanche;
        this.$onInit = () => beamjoyNow.requestAvalancheState();
    },
});
