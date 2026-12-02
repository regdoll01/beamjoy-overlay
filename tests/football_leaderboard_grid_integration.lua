-- Drives the real Football grid's accepted-goal and match-end paths with isolated dependencies.
local methods = {}
function methods:forEach(fn) for key, value in pairs(self) do fn(value, key) end end
function methods:keys() local out = {}; for key in pairs(self) do out[#out + 1] = key end; return out end
function methods:values() local out = {}; for _, value in pairs(self) do out[#out + 1] = value end; return out end
function methods:length() local n = 0; for _ in pairs(self) do n = n + 1 end; return n end
function methods:map(fn) local out = Table(); local i = 0; for key, value in pairs(self) do i = i + 1; out[i] = fn(value, key) end; return out end
function methods:find(fn) for key, value in pairs(self) do if fn(value, key) then return value end end end
function methods:filter(fn) local out = Table(); for key, value in pairs(self) do if fn(value, key) then out[key] = value end end; return out end
local mt = { __index = methods }
function Table() return setmetatable({}, mt) end
table.deepcopy = function(value)
    if type(value) ~= "table" then return value end
    local out = {}; for key, item in pairs(value) do out[key] = table.deepcopy(item) end; return out
end

-- Resolve from this file, independently of the machine and current working directory.
local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
local path = testsDir .. "/../BeamJoyServer/services/footballGrid.lua"
local stats = { acceptedGoals = 0, finishedMatches = {}, departed = {}, discarded = {} }
stats.recordAcceptedGoal = function(...) stats.acceptedGoals = stats.acceptedGoals + 1; return true end
stats.recordFinishedMatch = function(session)
    stats.finishedMatches[#stats.finishedMatches + 1] = { id = session.id, reason = session.winReason,
        winner = session.winner, debugSolo = session.debugSolo, departed = table.deepcopy(stats.departed) }
    return true
end
stats.captureMatchParticipant = function() return true end
stats.recordMatchParticipantLeft = function(_, participant)
    stats.departed[#stats.departed + 1] = participant.playerID
    return true
end
stats.captureDisconnect = function() end
stats.discardMatch = function(id) stats.discarded[#stats.discarded + 1] = id end
local env = setmetatable({
    Table = Table,
    GetCurrentTime = function() return 100 end,
    services_football = {}, services_vehiclePresets = {}, services_players = { players = Table() },
    services_identity = { getIdentityKey = function() return "account-display" end },
    services_permissions = {}, services_chat = {}, services_chatCommands = {}, services_lang = {},
    services_vehicles = {}, services_crews = {},
    communications_tx = { ALL_PLAYERS = "all", sendToPlayer = function() end },
    communications_rx = { addHandler = function() end },
    utils_async = { delayTask = function() end, removeTask = function() end },
    services_footballGoals = stats,
    LogError = function(s) error(s) end,
}, { __index = _G })
local chunk, err = loadfile(path); assert(chunk, err); setfenv(chunk, env)
local grid = chunk()
local session = {
    id = "grid-finish-session-01", state = "PLAY", starterID = 1, createdAt = 1, startedAt = 2,
    matchDeadlineAt = 1000, ballEpoch = 1, ballSpawnerID = 1, score = { 0, 0 },
    arena = { id = 1, name = "Test", ballModel = "ball", ballConfig = "ball", teamSpawns = { {}, {} },
        goals = {}, props = {} },
    settings = { scoreLimit = 1, matchDurationSec = 900, allowJoinInProgress = false,
        goalDebounceSec = 1, gridTimeout = 20, gridReadyTimeout = 3 },
    maxParticipants = 2, participants = Table(), goalSeqs = {},
    lastTouch = { playerID = 1, playerName = "p1", team = 1, at = 99 },
}
session.participants[1] = { playerID = 1, playerName = "p1", team = 1, leaderboardTeam = 1, goals = 0 }
session.participants[2] = { playerID = 2, playerName = "p2", team = 2, leaderboardTeam = 2, goals = 0 }
grid.sessions[session.id] = session

local checks = 0
local function check(label, condition)
    assert(condition, "FAIL " .. label); checks = checks + 1; print("PASS " .. label)
end
grid.footballGoal({ sender = { playerName = "p1" }, senderID = 1 }, session.id, 2, 700, "football", 1)
check("real accepted goal reached existing goal recorder", stats.acceptedGoals == 1)
check("goal completed the real grid session", session.state == "FINISHED" and session.winReason == "scoreLimit")
check("real endMatch calls persistent match recorder once", #stats.finishedMatches == 1)
check("end snapshot contains server winner", stats.finishedMatches[1].winner == 1)
grid.footballGoal({ sender = { playerName = "p1" }, senderID = 1 }, session.id, 2, 700, "football", 2)
grid.onSlowUpdate()
check("repeated final callbacks do not record a second result", #stats.finishedMatches == 1)

local draw = {
    id = "grid-draw-session-01", state = "PLAY", startedAt = 1, matchDeadlineAt = 99,
    score = { 0, 0 }, participants = Table(), arena = session.arena,
    settings = session.settings, maxParticipants = 2,
}
draw.participants[1] = { playerID = 1, playerName = "p1", team = 1 }
draw.participants[2] = { playerID = 2, playerName = "p2", team = 2 }
grid.sessions[draw.id] = draw
grid.onSlowUpdate()
check("real time-up path records a draw without a winner", draw.state == "FINISHED" and draw.winner == "draw" and
    stats.finishedMatches[#stats.finishedMatches].reason == "timeUp")

local leaver = {
    id = "grid-teamempty-session-01", state = "PLAY", starterID = 1, createdAt = 1, startedAt = 2,
    matchDeadlineAt = 1000, ballEpoch = 1, ballSpawnerID = 1, score = { 0, 0 },
    arena = session.arena, settings = session.settings, maxParticipants = 2, participants = Table(),
}
leaver.participants[1] = { playerID = 1, playerName = "p1", team = 1, leaderboardTeam = 1, goals = 0 }
leaver.participants[2] = { playerID = 2, playerName = "p2", team = 2, leaderboardTeam = 2, goals = 0 }
leaver.participants[3] = { playerID = 3, playerName = "p3", team = 1, leaderboardTeam = 1, goals = 0 }
grid.sessions[leaver.id] = leaver
grid.footballLeave({ sender = "p1", senderID = 1 }, leaver.id)
check("real voluntary leave records participant before removal", stats.departed[#stats.departed] == 1)
grid.onPlayerDisconnect(3)
local final = stats.finishedMatches[#stats.finishedMatches]
check("actual disconnect records participant before clearing roster", stats.departed[#stats.departed] == 3)
check("real teamEmpty path ends session with technical opponent win",
    leaver.state == "FINISHED" and leaver.winner == 2 and leaver.winReason == "teamEmpty")
check("teamEmpty final snapshot retains departure and winner", final.reason == "teamEmpty" and
    final.winner == 2 and final.departed[#final.departed] == 3)
local abrupt = {
    id = "grid-abort-session-01", state = "PLAY", startedAt = 2, score = { 0, 0 },
    participants = Table(), arena = session.arena, settings = session.settings,
}
abrupt.participants[1] = { playerID = 1, playerName = "p1", team = 1 }
grid.sessions[abrupt.id] = abrupt
local completedBeforeAbort = #stats.finishedMatches
grid.onMapChanged()
check("abrupt started-session removal invents no final result", #stats.finishedMatches == completedBeforeAbort)
local discardedAbort = false
for _, id in ipairs(stats.discarded) do if id == abrupt.id then discardedAbort = true end end
check("abrupt started-session removal discards provisional identities", discardedAbort)
print(string.format("PASS actual footballGrid completion integration %d/%d", checks, checks))
