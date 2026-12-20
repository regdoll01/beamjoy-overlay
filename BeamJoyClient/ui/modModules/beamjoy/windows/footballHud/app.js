// Compact football match HUD, fed by beamjoy/footballRunner.lua.
angular.module("beamjoy").component("bjFootballHud", {
    templateUrl: "/ui/modModules/beamjoy/windows/footballHud/app.html",
    controller: function ($rootScope, $scope, beamjoyStore) {
        const STATES = new Set(["LOBBY", "COUNTDOWN", "PLAY", "FINISHED"]);
        const finiteNumber = (value) => {
            if (value === null || value === undefined || value === "" || typeof value === "boolean") return null;
            const number = Number(value);
            return Number.isFinite(number) ? number : null;
        };
        const nonNegInt = (value) => {
            const number = finiteNumber(value);
            return number !== null && number >= 0 ? Math.floor(number) : 0;
        };
        const optionalSeconds = (value) => {
            const number = finiteNumber(value);
            return number !== null && number >= 0 ? number : null;
        };
        const emptyData = () => ({
            active: false, sessionId: null, state: null, arenaName: null, team: null, score: [0, 0],
            scoreLimit: null, matchSecondsLeft: null, countdownSecondsLeft: null,
            goalResetSecondsLeft: 0, resetReason: null, kickoffFreezeSecondsLeft: 0,
            respawnSecondsLeft: 0, gridReadySecondsLeft: null, participantCount: 0,
            readyCount: 0, lastGoal: null, lastGoalKey: null, winner: null, winReason: null,
        });
        const goalIdentity = (goal) => goal ? JSON.stringify([
            goal.at ?? null, Array.isArray(goal.score) ? goal.score : null,
            goal.team ?? null, goal.scorerID ?? null, goal.scorerName ?? null,
            goal.ownGoal === true, goal.seq ?? null,
        ]) : null;
        let unloaded = false;
        let destroyed = false;
        this.data = emptyData();
        this.phaseAnimToken = 0;
        this.countdownPulseToken = 0;
        this.scorePopToken = 0;
        this.goalHighlightToken = 0;

        const reset = () => {
            this.data = emptyData();
            this.countdownPulseToken = 0;
            this.scorePopToken = 0;
            this.goalHighlightToken = 0;
        };
        const applySnapshot = (snapshot) => {
            if (unloaded || destroyed) return;
            if (!snapshot || snapshot.active !== true || !STATES.has(snapshot.state)) {
                reset();
                return;
            }
            const previous = this.data;
            const rawScore = Array.isArray(snapshot.score) ? snapshot.score : [];
            const score = [nonNegInt(rawScore[0]), nonNegInt(rawScore[1])];
            const countdown = optionalSeconds(snapshot.countdownSecondsLeft);
            const goal = snapshot.lastGoal && typeof snapshot.lastGoal === "object" &&
                typeof snapshot.lastGoal.scorerName === "string"
                ? { scorerName: snapshot.lastGoal.scorerName, ownGoal: snapshot.lastGoal.ownGoal === true,
                    seq: finiteNumber(snapshot.lastGoal.seq) }
                : null;
            const next = {
                active: true, sessionId: snapshot.sessionId || null, state: snapshot.state,
                arenaName: typeof snapshot.arenaName === "string" ? snapshot.arenaName : null,
                team: snapshot.team === 1 || snapshot.team === 2 ? snapshot.team : null,
                score, scoreLimit: optionalSeconds(snapshot.scoreLimit),
                matchSecondsLeft: optionalSeconds(snapshot.matchSecondsLeft),
                countdownSecondsLeft: countdown === null ? null : Math.floor(countdown),
                goalResetSecondsLeft: nonNegInt(snapshot.goalResetSecondsLeft),
                resetReason: snapshot.resetReason === "outOfBounds" ? "outOfBounds" : null,
                kickoffFreezeSecondsLeft: nonNegInt(snapshot.kickoffFreezeSecondsLeft),
                respawnSecondsLeft: nonNegInt(snapshot.respawnSecondsLeft),
                gridReadySecondsLeft: optionalSeconds(snapshot.gridReadySecondsLeft),
                participantCount: nonNegInt(snapshot.participantCount), readyCount: nonNegInt(snapshot.readyCount),
                lastGoal: goal, lastGoalKey: goal ? goalIdentity(snapshot.lastGoal) : null,
                winner: snapshot.winner === "draw" || snapshot.winner === 1 || snapshot.winner === 2
                    ? snapshot.winner : null,
                winReason: typeof snapshot.winReason === "string" ? snapshot.winReason : null,
            };
            if (previous.state !== next.state || previous.sessionId !== next.sessionId) {
                this.phaseAnimToken++;
                this.countdownPulseToken = 0;
                this.scorePopToken = 0;
                this.goalHighlightToken = 0;
            }
            if (previous.active && previous.sessionId === next.sessionId &&
                previous.state === "COUNTDOWN" && next.state === "COUNTDOWN" &&
                previous.countdownSecondsLeft !== next.countdownSecondsLeft) this.countdownPulseToken++;
            if (previous.active && next.sessionId !== null && previous.sessionId === next.sessionId &&
                (previous.state === "PLAY" || previous.state === "FINISHED") &&
                previous.state === next.state && previous.arenaName === next.arenaName &&
                (previous.score[0] !== score[0] || previous.score[1] !== score[1])) this.scorePopToken++;
            if (previous.active && previous.sessionId === next.sessionId && previous.state === next.state && goal &&
                previous.lastGoalKey !== next.lastGoalKey) this.goalHighlightToken++;
            this.data = next;
        };

        const offHud = $rootScope.$on("BJFootballHud", (_, data) => applySnapshot(data));
        const offUnload = $rootScope.$on("BJUnload", () => { unloaded = true; reset(); });
        $scope.$on("$destroy", () => {
            destroyed = true;
            offHud();
            offUnload();
            reset();
        });

        this.$onInit = () => {
            if (destroyed) return;
            unloaded = false;
            reset();
            beamjoyStore.send("BJFootballHudRequest");
        };
        this.formatTime = (seconds) => {
            const value = optionalSeconds(seconds);
            if (value === null) return "—";
            const total = Math.floor(value);
            return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, "0")}`;
        };
    },
});
