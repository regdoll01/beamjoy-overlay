-- Exercise the real Avalanche grid's full lifecycle fixture with a persistence spy.
local script = debug.getinfo(1, "S").source:sub(2)
local testsDir = script:match("^(.*)[/\\][^/\\]+$") or "."
local recorded, seen = {}, {}
local files, dirs, listing = {}, { db = true }, {}
dao_main = {
    getDbPath = function() return "db" end,
    get = function(path) return files["db/" .. path] end,
    save = function(path, row)
        files["db/" .. path] = row
        listing[#listing + 1] = path:match("[^/]+$")
    end,
}
FS = {
    Exists = function(path) return dirs[path] or files[path] ~= nil end,
    CreateDirectory = function(path) dirs[path] = true end,
    ListFiles = function() return listing end,
}
LogError = function() end
local dao = dofile(testsDir .. "/../BeamJoyServer/dao/avalancheLeaderboard.lua")
services_avalancheLeaderboard = {
    recordFinishedRound = function(sessionId, round, trackId, difficulty, startedAt, playerID, playerName, elapsedMs, serverNow)
        local key = tostring(sessionId) .. ":" .. tostring(round)
        assert(not seen[key], "duplicate authoritative finish " .. key)
        assert(type(startedAt) == "number" and startedAt > 0)
        assert(type(serverNow) == "number" and serverNow >= startedAt)
        assert(type(playerID) == "number" and type(playerName) == "string")
        assert(type(elapsedMs) == "number" and elapsedMs >= 0 and elapsedMs <= 3600000)
        assert(trackId == "Bumps" or trackId == "Straight Up")
        assert(difficulty == "easy" or difficulty == "medium" or difficulty == "hard")
        seen[key] = true
        recorded[#recorded + 1] = { sessionId = sessionId, round = round, playerID = playerID }
        if #recorded == 1 then error("injected DAO failure") end
        return dao.recordRound({ schemaVersion = 1, sessionId = sessionId, round = round,
            trackId = trackId, difficulty = difficulty, elapsedMs = elapsedMs,
            beammpID = "account-" .. playerID, name = playerName })
    end,
}
dofile(testsDir .. "/avalanche_lifecycle_regression.lua")
assert(#recorded >= 4, "expected several real accepted finishes")
assert(#listing == #recorded - 1, "every later accepted finish persists exactly once")
local board = dao.board(nil, 1, "finishes")
local finishes = 0
for _, row in ipairs(board.rows) do finishes = finishes + row.finishes end
assert(finishes == #listing and board.mine == nil, "only confirmed finishers appear in the ledger")
local bySession = {}
for _, row in ipairs(recorded) do
    bySession[row.sessionId] = bySession[row.sessionId] or {}
    bySession[row.sessionId][row.round] = true
end
local repeated = false
for _, rounds in pairs(bySession) do
    local count = 0
    for _ in pairs(rounds) do count = count + 1 end
    if count >= 2 then repeated = true end
end
assert(repeated, "same session should have independent round events")
-- Use the real persistence service after the lifecycle fixture to pin its
-- wall-clock contract without changing the grid's existing finish behavior.
dao_avalancheLeaderboard = dao
local realService = dofile(testsDir .. "/../BeamJoyServer/services/avalancheLeaderboard.lua")
realService.captureAuth("Player 99", "", false, { beammp = "clock-check" })
realService.onPlayerConnecting(99)
assert(not realService.recordFinishedRound("avalanche-clock-2", 1, "Bumps", "medium",
    100, 99, "Player 99", 1000, 102), "two-second claim entered leaderboard")
assert(not realService.recordFinishedRound("avalanche-clock-4", 1, "Bumps", "medium",
    100, 99, "Player 99", 4000, 104), "four-second run entered leaderboard")
assert(dao.board("clock-check", 1).mine == nil, "short runs changed leaderboard")
assert(realService.recordFinishedRound("avalanche-clock-12", 1, "Bumps", "medium",
    100, 99, "Player 99", 0, 112), "twelve-second finish not recorded")
assert(dao.board("clock-check", 1).mine.bestTimeMs == 12000, "zero claim undercut server floor")
realService.captureAuth("Player 100", "", false, { beammp = "clock-legit" })
realService.onPlayerConnecting(100)
assert(realService.recordFinishedRound("avalanche-clock-legit", 1, "Bumps", "medium",
    100, 100, "Player 100", 12345, 112), "legitimate finish not recorded")
assert(dao.board("clock-legit", 1).mine.bestTimeMs == 12345, "fractional client time lost")
print("PASS Avalanche leaderboard grid integration: real finish hook, unique round keys, contained failure")
