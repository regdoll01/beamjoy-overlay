// Lightweight UI-side copy of the server's FINISHED Football snapshot. Keep the result after
// the server's 10-second retention and BJFootballSession(null), but never across servers.
angular.module("beamjoy").service("beamjoyFootballResults", function ($rootScope, $filter) {
    const translate = $filter("translate");
    const history = new Map();
    this.selectedId = null;

    const count = (value) => {
        const n = Number(value);
        return Number.isFinite(n) && n > 0 ? Math.floor(n) : 0;
    };
    const row = (p) => ({
        playerID: p.playerID,
        name: p.displayName || p.playerName || String(p.playerID),
        team: Number(p.team) === 1 || Number(p.team) === 2 ? Number(p.team) : null,
        goals: count(p.goals),
        ownGoals: count(p.ownGoals),
        touches: count(p.touches),
    });
    const save = (session) => {
        // No PLAY/tick data are used here: a departed player's last observed counter is NOT a
        // final statistic. The server may provide resultParticipants to retain departed players.
        const activeIds = new Set((Array.isArray(session.participants) ? session.participants : [])
            .map((p) => String(p.playerID)));
        const source = Array.isArray(session.resultParticipants)
            ? session.resultParticipants : (Array.isArray(session.participants) ? session.participants : []);
        const players = source.filter((p) => p && p.playerID != null).map((p, index) => ({
            ...row(p), resultKey: index,
            left: p.left === true || !activeIds.has(String(p.playerID)),
        })).sort((a, b) => (a.team || 3) - (b.team || 3) ||
            String(a.name).localeCompare(String(b.name)) || String(a.playerID).localeCompare(String(b.playerID)));
        history.delete(session.id);
        history.set(session.id, {
            id: session.id,
            arenaName: session.arenaName || "",
            score: [count(session.score && session.score[0]), count(session.score && session.score[1])],
            winner: session.winner,
            winReason: session.winReason,
            players,
        });
        while (history.size > 5) history.delete(history.keys().next().value);
        $rootScope.$broadcast("BJFootballResultsUpdated", session.id);
    };

    $rootScope.$on("BJFootballSession", (_, session) => {
        if (session && session.id && session.state === "FINISHED") save(session);
    });
    $rootScope.$on("BJUnload", () => {
        history.clear();
        this.selectedId = null;
        $rootScope.$broadcast("BJFootballResultsUpdated", null);
    });

    this.latest = () => {
        const values = [...history.values()];
        return values[values.length - 1] || null;
    };
    this.get = (sessionId) => {
        if (sessionId || this.selectedId) return history.get(sessionId || this.selectedId) || null;
        return this.latest();
    };
    // Shared entry point for the notice and for Activities > Football's optional persistent link.
    this.open = (infoPanel, sessionId) => {
        const latest = [...history.values()];
        this.selectedId = sessionId || (latest.length ? latest[latest.length - 1].id : null);
        infoPanel.open(translate("beamjoy.window.main.tabs.football.title"), [{
            id: "results",
            title: "beamjoy.window.main.tabs.football.results.title",
            template: "<bj-football-info-results></bj-football-info-results>",
        }], "results");
        $rootScope.$broadcast("BJFootballResultsUpdated", this.selectedId);
    };
});

// Eagerly start listening, including when the results panel has never been opened.
angular.module("beamjoy").run(["beamjoyFootballResults", function () {}]);
