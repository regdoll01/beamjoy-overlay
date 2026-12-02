-- Persistence/auth/finish-snapshot regression using the real DAO and service modules.
local files, dirs = {}, { ["db"] = true }
local function normalize(path) return tostring(path):gsub("\\", "/"):gsub("/+", "/") end
dao_main = {
    getDbPath = function() return "db" end,
    get = function(path) return files[normalize("db/" .. path)] end,
    save = function(path, value)
        path = normalize(path)
        local parent = path:match("^(.*)/[^/]+$")
        dirs[parent] = true
        files[normalize("db/" .. path)] = value
        local name = path:match("([^/]+)$")
        local dir = parent
        if dir and dir:sub(1, 3) == "db/" then dir = dir:sub(4) end
        files["__listed:" .. normalize("db/" .. dir)] = files["__listed:" .. normalize("db/" .. dir)] or {}
        table.insert(files["__listed:" .. normalize("db/" .. dir)], name)
    end,
}
FS = {
    Exists = function(path) path = normalize(path); return dirs[path] == true or files[path] ~= nil end,
    CreateDirectory = function(path) dirs[normalize(path)] = true end,
    ListFiles = function(path)
        local key = "__listed:" .. normalize(path)
        if not files[key] then return {} end
        return files[key]
    end,
}
function LogError(s) error(s) end

local function module(path) local f, e = loadfile(path); assert(f, e); return f() end
-- Resolve from this file, independently of the machine and current working directory.
local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
local root = testsDir .. "/../BeamJoyServer/"
local dao = module(root .. "dao/footballGoals.lua")
local function check(label, actual, expected)
    assert(actual == expected, label .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected))
    print("PASS " .. label)
end
local function findRow(board, name)
    for _, row in ipairs(board.rows) do if row.name == name then return row end end
    return board.mine and board.mine.name == name and board.mine or nil
end

-- Existing accepted goal events are deliberately legacy goals-only rows and must remain intact.
files["db/footballGoals/events/legacy-session-001-1.json"] = {
    sessionId = "legacy-session-001", epoch = 1, beammpID = "acct-legacy", name = "OldName" }
files["db/footballGoals/events/legacy-session-001-2.json"] = {
    sessionId = "legacy-session-001", epoch = 2, beammpID = "acct-legacy", name = "OldName" }
-- The test FS needs directory enumeration for seeded fixtures too.
files["__listed:db/footballGoals/events"] = {
    "legacy-session-001-1.json", "legacy-session-001-2.json" }

check("legacy goals preserved", dao.board(nil, 1, "goals").rows[1].goals, 2)
check("legacy goal row has no invented matches", dao.board("acct-legacy", 1, "goals").mine.games, 0)
check("legacy goals-only rate is nil", dao.board("acct-legacy", 1, "goals").mine.rate, nil)

check("new accepted goal appends", dao.record("normal-match-001", 1, "acct-a", "Alice"), true)
check("repeated goal/session event deduplicates", dao.record("normal-match-001", 1, "acct-a", "Alice"), false)
check("final result writes once", dao.recordMatch("normal-match-001", {
    { beammpID = "acct-a", name = "Alice", won = true },
    { beammpID = "acct-b", name = "Bob", won = false },
    { beammpID = "acct-b", name = "Bob renamed", won = false },
}), true)
check("repeated final result deduplicates", dao.recordMatch("normal-match-001", {
    { beammpID = "acct-a", name = "Alice", won = true },
}), false)

-- Simulate a process restart: a newly loaded actual DAO must reconstruct totals from disk.
dao = module(root .. "dao/footballGoals.lua")
local afterReload = dao.board("acct-a", 1, "wins")
local alice = findRow(afterReload, "Alice")
check("match persisted across DAO reload", alice.games, 1)
check("winner persisted across DAO reload", alice.wins, 1)
check("rate = wins / matches", alice.rate, 1)
check("goal event survived match ledger extension", dao.board("acct-a", 1, "goals").mine.goals, 1)
local bob = dao.board("acct-b", 1, "games").mine
check("draw/loser-safe zero win rate", bob.rate, 0)
check("opaque account IDs absent from public rows", dao.board("acct-a", 1, "wins").rows[1].beammpID, nil)

check("invalid guest marker rejected", dao.validID("guest"), nil)
check("reused playerID identities remain opaque distinct keys", dao.validID("acct-a") ~= dao.validID("acct-b"), true)

-- More than one page, all equal metric: stable tie break, bounded page, rank and zero denominator.
local many = {}
for i = 1, 55 do many[#many + 1] = { beammpID = "page-" .. string.format("%03d", i), name = "Tie" .. string.format("%03d", i), won = false } end
check("page fixture saved", dao.recordMatch("page-session-001", many), true)
local p1 = dao.board(nil, 1, "rate")
local p2 = dao.board(nil, 2, "rate")
local p1again = dao.board(nil, 1, "rate")
check("pages split deterministically", #p1.rows, 50)
check("second page remaining rows", #p2.rows, 8)
check("zero-denominator has no numeric rate", p2.rows[#p2.rows].rate, nil)
check("board sort is echoed", p1.sort, "rate")
check("ties have deterministic ordering", p1.rows[1].name, p1again.rows[1].name)
local payloadJSON = {}
for _, row in ipairs(p1.rows) do
    for key, value in pairs(row) do
        assert(key ~= "id" and key ~= "beammpID", "public payload exposes an account key")
        if type(value) == "string" then payloadJSON[#payloadJSON + 1] = value end
    end
end
local publicStrings = table.concat(payloadJSON, "|")
assert(not publicStrings:find("acct%-a") and not publicStrings:find("acct%-legacy"),
    "public leaderboard contains an account identifier")
print("PASS account identifiers are absent from every public leaderboard row")
print("PASS DAO Football leaderboard persistence regressions")

-- The real service binds identities only through fresh BeamMP auth and emits no IDs publicly.
local authNames, liveNames, captured = {}, {}, {}
local players = { pending = {} }
players.find = function(_, predicate)
    for _, p in pairs(liveNames) do if predicate(p) then return p end end
end
players.__index = function(_, name) return liveNames[name] end
setmetatable(players, players)
services_players = { players = players, pending = players.pending }
MP = { GetPlayerName = function(id) return authNames[id] end }
dao_footballGoals = {
    validID = dao.validID,
    recordMatch = function(id, rows)
        captured[#captured + 1] = { id = id, rows = rows }
        return dao.recordMatch(id, rows)
    end,
}
GetCurrentTime = function() return 100 end
communications_rx = { addHandler = function() end }
communications_tx = { sendToPlayer = function() end }
local service = module(root .. "services/footballGoals.lua")
local function authConnect(playerID, name, account, guest)
    for oldName, oldPlayer in pairs(liveNames) do
        if oldPlayer.playerID == playerID then liveNames[oldName] = nil end
    end
    authNames[playerID] = name
    liveNames[name] = { playerID = playerID, playerName = name, guest = guest == true }
    players.pending[name] = { guest = guest == true, beammpID = account }
    service.onPlayerAuth(name, "user", guest == true, { beammp = account })
    service.onPlayerConnecting(playerID)
    players.pending[name] = nil
end
local function participants(rows)
    return { forEach = function(_, callback) for _, p in ipairs(rows) do callback(p) end end }
end
authConnect(1, "Alicia", "acct-a", false)
authConnect(2, "Bobby", "acct-b", false)
authConnect(3, "Guest", "guest", true)
local function finish(id, reason, extra)
    local p = {
        { playerID = 1, team = 1, leaderboardTeam = 1 },
        { playerID = 2, team = 2, leaderboardTeam = 2 },
    }
    for _, x in ipairs(extra or {}) do p[#p + 1] = x end
    return service.recordFinishedMatch({ id = id, startedAt = 1, state = "FINISHED", winner = 1,
        winReason = reason, participants = participants(p) })
end
check("ordinary scoreLimit completion counted", finish("service-match-001", "scoreLimit"), true)
check("one finish snapshot per account", #captured[#captured].rows, 2)
local function capturedByID(rows, id)
    for _, row in ipairs(rows) do if row.beammpID == id then return row end end
end
check("current authenticated winner receives win", capturedByID(captured[#captured].rows, "acct-a").outcome, "win")
check("debugSolo excluded", service.recordFinishedMatch({ id = "debug-match-001", startedAt = 1,
    debugSolo = true, winReason = "scoreLimit", winner = 1, participants = participants({}) }), false)
check("cancel/lobby without final result excluded", service.recordFinishedMatch({ id = "cancel-match-01",
    winReason = "cancelled", participants = participants({}) }), false)
service.captureMatchParticipant("team-empty-001", 1, 1)
service.captureMatchParticipant("team-empty-001", 2, 2)
service.recordMatchParticipantLeft("team-empty-001", { playerID = 1, team = 1 })
check("teamEmpty final is recorded as a technical win", service.recordFinishedMatch({ id = "team-empty-001",
    startedAt = 1, winner = 2, winReason = "teamEmpty", participants = participants({
        { playerID = 2, team = 2, leaderboardTeam = 2 },
    }) }), true)
check("teamEmpty leaver is a loss, not a win", capturedByID(captured[#captured].rows, "acct-a").outcome, "loss")
check("teamEmpty remaining opponent gets technical win", capturedByID(captured[#captured].rows, "acct-b").outcome, "win")
check("draw is a completed match but grants no win", service.recordFinishedMatch({ id = "draw-match-001",
    startedAt = 1, winner = "draw", winReason = "timeUp", participants = participants({
        { playerID = 1, team = 1, leaderboardTeam = 1 }, { playerID = 2, team = 2, leaderboardTeam = 2 },
    }) }), true)
check("draw is explicitly not a loss", capturedByID(captured[#captured].rows, "acct-a").outcome, "draw")
local storedDraw = dao_main.get("footballGoals/matches/draw-match-001.json")
local storedDrawRow
for _, row in ipairs(storedDraw.players) do if row.beammpID == "acct-a" then storedDrawRow = row end end
check("draw outcome persists distinctly through storage", storedDrawRow.outcome, "draw")
service.captureMatchParticipant("leave-draw-session", 2, 2)
service.recordMatchParticipantLeft("leave-draw-session", { playerID = 2, team = 2, leaderboardTeam = 2 })
check("leave during a draw remains a draw, not a loss", service.recordFinishedMatch({
    id = "leave-draw-session", startedAt = 1, winner = "draw", winReason = "timeUp",
    participants = participants({ { playerID = 1, team = 1, leaderboardTeam = 1 } }),
}), true)
check("departed account outcome remains draw", capturedByID(captured[#captured].rows, "acct-b").outcome, "draw")
check("changed-side participant is a match loss, never a win", service.recordFinishedMatch({ id = "changed-match-001",
    startedAt = 1, winner = 2, winReason = "timeUp", participants = participants({
        { playerID = 1, team = 2, leaderboardTeam = 1 },
    }) }), true)
check("changed-side player receives no win", capturedByID(captured[#captured].rows, "acct-a").outcome, "loss")
check("guest cannot be counted", service.recordFinishedMatch({ id = "guest-match-001", startedAt = 1,
    winner = 1, winReason = "timeUp", participants = participants({
        { playerID = 3, team = 1, leaderboardTeam = 1 },
    }) }), false)
check("reused playerID replaces old identity only after fresh auth", (function()
    authConnect(1, "NewName", "acct-c", false)
    return service.recordFinishedMatch({ id = "reuse-match-001", startedAt = 1, winner = 1,
        winReason = "timeUp", participants = participants({
            { playerID = 1, team = 1, leaderboardTeam = 1 },
        }) }) and captured[#captured].rows[1].beammpID == "acct-c"
end)(), true)
service.captureMatchParticipant("disconnect-match-01", 2, 2)
service.captureDisconnect(2)
service.onPlayerDisconnect(2)
liveNames.Bobby = nil
authNames[2] = nil
check("disconnect after auth mapping is cleared remains a match loss", service.recordFinishedMatch({
    id = "disconnect-match-01", startedAt = 1, winner = 1, winReason = "scoreLimit",
    participants = participants({ { playerID = 1, team = 1, leaderboardTeam = 1 } }),
}), true)
check("departed auth snapshot survives disconnect callback", capturedByID(captured[#captured].rows, "acct-b").outcome, "loss")
authConnect(4, "AliceAfterRename", "acct-a", false)
authConnect(5, "AliceRejoined", "acct-a", false)
check("renamed/rejoined authenticated account is counted once per session", service.recordFinishedMatch({
    id = "rejoin-match-001", startedAt = 1, winner = 1, winReason = "scoreLimit",
    participants = participants({
        { playerID = 4, team = 1, leaderboardTeam = 1 },
        { playerID = 5, team = 1, leaderboardTeam = 1 },
    }),
}), true)
check("rejoin duplicate account is stored once", #captured[#captured].rows, 1)
check("rejoin keeps opaque account identity, not the name", captured[#captured].rows[1].beammpID, "acct-a")
service.captureMatchParticipant("leave-rejoin-session", 4, 1)
service.recordMatchParticipantLeft("leave-rejoin-session", { playerID = 4, team = 1, leaderboardTeam = 1 })
authConnect(6, "AliceRejoinedAgain", "acct-a", false)
service.captureMatchParticipant("leave-rejoin-session", 6, 1)
check("rejoin cannot erase a previously recorded leave", service.recordFinishedMatch({
    id = "leave-rejoin-session", startedAt = 1, winner = 1, winReason = "scoreLimit",
    participants = participants({ { playerID = 6, team = 1, leaderboardTeam = 1 } }),
}), true)
check("rejoined account still receives one frozen loss", capturedByID(captured[#captured].rows, "acct-a").outcome, "loss")
check("legacy goal counts unaffected by service snapshots", dao.board("acct-a", 1, "goals").mine.goals, 1)
local dedupRows = {
    { beammpID = "acct-dedup", name = "Dedup", outcome = "loss" },
    { beammpID = "acct-dedup", name = "Dedup renamed", outcome = "win" },
}
check("same account/session cannot double-count or upgrade loss to win", dao.recordMatch("dedup-session-01", dedupRows), true)
check("same session retry cannot rewrite outcome after reload", dao.recordMatch("dedup-session-01", {
    { beammpID = "acct-dedup", name = "Dedup", outcome = "win" },
}), false)
dao = module(root .. "dao/footballGoals.lua")
local dedupReload = dao.board("acct-dedup", 1, "games").mine
check("dedup match counted once after DAO reload", dedupReload.games, 1)
check("first frozen outcome remains a loss after reload", dedupReload.wins, 0)
check("draw did not contribute a win", dao.board("acct-a", 1, "wins").mine.wins, 3)
print("PASS actual footballGoals service identity/result-policy regressions")
