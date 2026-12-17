angular.module("beamjoy").component("bjMainAvalanche", {
    templateUrl: "/ui/modModules/beamjoy/windows/main/avalanche/app.html",
    controller: function ($rootScope, $scope, beamjoyStore, $filter) {
        this.state = { active: false };
        // bj-select's one-way options binding must stay referentially stable between
        // server updates. A map() call in the template creates a new array on every
        // digest, so Angular repeatedly updates/rebuilds the select while opening it.
        this.trackOptions = [];
        this.difficultyOptions = ["easy", "medium", "hard", "extreme"].map((value) => ({
            value,
            label: $filter("translate")(`beamjoy.window.main.tabs.avalanche.difficulty.${value}`),
        }));
        const off = $rootScope.$on("BJAvalancheState", (_, state) => {
            this.state = state || { active: false };
            this.trackOptions = this.tracks().map((track) => ({ value: track.id, label: track.id }));
            if (this.state.trackId) this.selectedTrack = this.state.trackId;
            this.difficulty = this.state.difficulty || "medium";
            this.poolSize = Number(this.state.poolSize || 8);
            this.releaseInterval = Number(this.state.releaseInterval || 3);
            if (this.tracks().length && !this.tracks().some((track) => track.id === this.trackId)) {
                this.trackId = this.tracks()[0].id;
            }
        });
        this.trackId = "Bumps";
        this.self = () => beamjoyStore.players.self || null;
        this.me = () => {
            const player = this.self();
            return player && (this.state.participants || []).find((p) =>
                String(p.playerID) === String(player.playerID) ||
                (!!player.playerName && p.playerName === player.playerName));
        };
        this.isHost = () => {
            const player = this.self();
            return !!player && String(this.state.hostID) === String(player.playerID);
        };
        this.create = () => beamjoyStore.send("BJAvalancheCreate", [this.trackId]);
        this.selectTrack = (value) => {
            if (value !== undefined) this.selectedTrack = value;
            beamjoyStore.send("BJAvalancheSetTrack", [this.state.sessionId, this.selectedTrack]);
        };
        this.setDifficulty = (value) => {
            this.difficulty = value;
            const presets = { easy: [4, 5], medium: [8, 3], hard: [12, 1.5], extreme: [16, 1] };
            if (presets[value]) [this.poolSize, this.releaseInterval] = presets[value];
        };
        this.savePool = () => beamjoyStore.send("BJAvalancheSetPool", [this.state.sessionId, {
            difficulty: this.difficulty, poolSize: Number(this.poolSize), releaseInterval: Number(this.releaseInterval),
        }]);
        this.join = (id) => beamjoyStore.send("BJAvalancheJoin", [id]);
        this.start = () => beamjoyStore.send("BJAvalancheStart", [this.state.sessionId]);
        this.leave = () => beamjoyStore.send("BJAvalancheLeave", [this.state.sessionId]);
        this.tracks = () => Array.isArray(this.state.availableTracks) ? this.state.availableTracks : [];
        this.countdown = () => {
            if (this.state.phase !== "COUNTDOWN" || !this.state.countdownEndsAt) return null;
            return Math.max(0, Number(this.state.countdownEndsAt) - Number(this.state.serverTime || 0));
        };
        this.preparation = () => this.state.startBarrier || { ready: 0, expected: 0 };
        this.preparedProps = () => (this.state.poolPlan || []).filter((item) =>
            item.status === "HELD" || item.status === "RELEASE_COMMAND_APPLIED").length;
        this.$onInit = () => beamjoyStore.send("BJAvalancheStateRequest");
        $scope.$on("$destroy", off);
    },
});
