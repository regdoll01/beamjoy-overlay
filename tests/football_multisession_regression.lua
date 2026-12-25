-- Verifies session isolation, ball reports and arena reservations in the real Football grid.
local methods = {}
function methods:forEach(fn) for key, value in pairs(self) do fn(value, key) end end
function methods:keys() local out = {}; for key in pairs(self) do out[#out + 1] = key end; return out end
function methods:values() local out = {}; for _, value in pairs(self) do out[#out + 1] = value end; return out end
function methods:every(fn) for key, value in pairs(self) do if not fn(value, key) then return false end end; return true end
function methods:length() local n = 0; for _ in pairs(self) do n = n + 1 end; return n end
function methods:map(fn) local out = Table(); local i = 0; for key, value in pairs(self) do i = i + 1; out[i] = fn(value, key) end; return out end
function methods:find(fn) for key, value in pairs(self) do if fn(value, key) then return value end end end
local mt = { __index = methods }
function Table() return setmetatable({}, mt) end
table.deepcopy = function(value)
    if type(value) ~= "table" then return value end
    local out = {}; for key, item in pairs(value) do out[key] = table.deepcopy(item) end; return out
end
table.clone = function(value) return table.deepcopy(value) end
math.clamp = function(value, min, max) return math.max(min, math.min(max, value)) end

local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\\\][^/\\\\]+$") or "."
local gridPath = testsDir .. "/../BeamJoyServer/services/footballGrid.lua"
local arenas = {}
local baseDefaults = {
    scoreLimit = 3, matchDurationSec = 300, allowJoinInProgress = false,
    goalResetDelaySec = 2, kickoffFreezeSec = 1, respawnFreezeSec = 1,
    gridReadyTimeout = 10, gridTimeout = 120, countdown = 3, touchCooldownMs = 100, goalDebounceSec = 0.5,
}
local function arena(id)
    return {
        id = id, name = "Arena " .. id, enabled = true,
        ballModel = "ball", ballConfig = "ball",
        ballSpawn = { x = id * 100, y = 0, z = 0 },
        goals = { { x = 1 }, { x = 2 } },
        teamSpawns = {
            { { x = id * 100, y = 1, z = 0 }, { x = id * 100, y = 2, z = 0 } },
            { { x = id * 100, y = 3, z = 0 }, { x = id * 100, y = 4, z = 0 } },
        },
        defaults = table.deepcopy(baseDefaults), vehiclePresetId = 1,
        bounds = { center = { x = id * 100, y = 0, z = -5 }, width = 20, length = 20, height = 15, yaw = 0 },
    }
end
for id = 1, 5 do arenas[id] = arena(id) end
arenas[3].bounds = { center = { x = 116, y = 0, z = -5 }, width = 18, length = 28, height = 15, yaw = 45 }
arenas[4].bounds = nil
arenas[5].props = { { kind = "static", solid = true, pos = { x = 100, y = 0, z = 0 } } }

local taskKeys, removedTaskKeys, messages, uuid, currentTime = {}, {}, {}, 0, 100
local env = setmetatable({
    Table = Table,
    utils_activityBounds = dofile(testsDir .. "/../BeamJoyServer/utils/activityBounds.lua"),
    UUID = function() uuid = uuid + 1; return "football-session-" .. uuid end,
    GetCurrentTime = function() return currentTime end,
    services_football = {
        getArena = function(id) return arenas[tonumber(id)] end,
        sanitizeDefaults = function(value) return table.deepcopy(value or baseDefaults) end,
    },
    services_vehiclePresets = {
        getById = function(id) return { id = id, name = "test cars", entries = { "car" } } end,
    },
    services_players = { players = Table() },
    MP = { GetPositionRaw = function() return { pos = { x = 100, y = 0, z = 0 } } end },
    services_identity = { getIdentityKey = function(id) return "player-" .. tostring(id) end },
    services_permissions = { isStaff = function() return false end },
    services_chat = {}, services_chatCommands = {}, services_lang = {}, services_vehicles = {},
    services_crews = { pullIn = function() end },
    communications_tx = {
        ALL_PLAYERS = "all",
        sendToPlayer = function(target, event, payload)
            messages[#messages + 1] = { target = target, event = event, payload = payload }
        end,
    },
    communications_rx = { addHandler = function() end },
    utils_async = {
        delayTask = function(fn, seconds, key) taskKeys[key] = fn end,
        removeTask = function(key) removedTaskKeys[key] = true; taskKeys[key] = nil end,
    },
    services_footballGoals = { discardMatch = function() end },
    LogWarn = function() end, LogError = function(message) error(message) end,
}, { __index = _G })
local chunk, err = loadfile(gridPath); assert(chunk, err); setfenv(chunk, env)
local grid = chunk()

local checks = 0
local function check(label, condition)
    assert(condition, "FAIL " .. label); checks = checks + 1; print("PASS " .. label)
end
local function ctxt(id)
    return { sender = { playerName = "p" .. id, lang = "en-US" }, senderID = id, time = 100 }
end

local aId = grid.footballStart(ctxt(1), 1, { goalCollision = true })
local a = grid.sessions[aId]
check("first arena creates a session", a ~= nil and a.arena.id == 1)
grid.footballJoin(ctxt(2), aId)
check("first session has its own two-player roster", a.participants[1] ~= nil and a.participants[2] ~= nil)
grid.footballJoin(ctxt(5), aId)
grid.footballJoin(ctxt(6), aId)
check("session A can retain a full roster for active owner-leave coverage",
    a.participants:length() == 4 and a.participants[5] ~= nil and a.participants[6] ~= nil)

local blockedId = grid.footballStart(ctxt(3), 1)
check("same physical arena cannot host a second live session", blockedId == nil and grid.sessions:length() == 1)

check("different id with overlapping rotated bounds is rejected", grid.footballStart(ctxt(3), 3) == nil)
check("legacy arena without bounds cannot coexist", grid.footballStart(ctxt(3), 4) == nil)

check("arena with solid props of uncertified footprint must run alone", grid.footballStart(ctxt(3), 5) == nil)

local bId = grid.footballStart(ctxt(3), 2, { goalCollision = false })
local b = grid.sessions[bId]
grid.footballJoin(ctxt(4), bId)
check("different arena starts a simultaneous independent session",
    b ~= nil and b.id ~= a.id and b.arena.id == 2 and b.participants[3] ~= nil and b.participants[4] ~= nil)
check("arena-specific async tasks have distinct keys",
    taskKeys["BJFootballGrid-" .. a.id .. "-gridTimeout"] ~= nil and
    taskKeys["BJFootballGrid-" .. b.id .. "-gridTimeout"] ~= nil)

grid.footballJoin(ctxt(7), "wrong-session-id")
grid.footballLeave(ctxt(3), "wrong-session-id")
check("wrong sessionId cannot join or remove another session's participant",
    b.participants[3] ~= nil and grid.findSessionByParticipant(7) == nil)

a.participants[1].team, a.participants[2].team = 1, 2
a.participants[5].team, a.participants[6].team = 1, 2
b.participants[3].team, b.participants[4].team = 1, 2
a.state, b.state = "COUNTDOWN", "COUNTDOWN"
grid.beginMatch(aId)
currentTime = 110
grid.beginMatch(bId)
check("both distinct arenas transition into active matches", a.state == "PLAY" and b.state == "PLAY")
check("active match deadlines stay scoped to their sessions",
    a.matchDeadlineAt == 400 and b.matchDeadlineAt == 410 and a.matchDeadlineAt ~= b.matchDeadlineAt)
a.kickoffFreezeUntil, b.kickoffFreezeUntil = nil, nil
env.services_players.players[1] = { playerID = 1, vehicles = Table() }
env.services_players.players[1].vehicles[1] = { vid = 101, jbeam = "ball" }
env.services_players.players[3] = { playerID = 3, vehicles = Table() }
env.services_players.players[3].vehicles[1] = { vid = 201, jbeam = "ball" }
grid.footballTouch(ctxt(1), aId, 201, "football")
grid.footballGoal(ctxt(1), aId, 1, 201, "football", 1)
check("own session cannot consume another arena's ball identity",
    a.ball == nil and a.score[2] == 0 and a.lastTouch == nil)
grid.footballGoal(ctxt(1), aId, 1, 101, "football", 1)
grid.footballGoal(ctxt(3), bId, 1, 201, "football", 1)
check("valid goals update each session independently with collision enabled or disabled",
    grid.buildPayload(a).settings.goalCollision == true and grid.buildPayload(b).settings.goalCollision == false and
    a.score[2] == 1 and b.score[2] == 1 and a.lastGoal.vid == 101 and b.lastGoal.vid == 201)
grid.footballGoal(ctxt(1), bId, 1, 202, "football", 2)
check("goal event with a participant from another session is ignored",
    b.score[2] == 1 and b.lastGoal.vid == 201 and b.state == "PLAY")

currentTime = currentTime + 3
grid.onSlowUpdate()
local reusedEpoch = a.ballEpoch
grid.footballGoal(ctxt(1), aId, 3, 101, "football", 2, reusedEpoch)
grid.footballGoal(ctxt(3), bId, 3, 201, "football", 2, b.ballEpoch)
check("invalid defended team cannot change score or sequence with either collision setting",
    a.score[1] == 0 and b.score[1] == 0 and a.score[2] == 1 and b.score[2] == 1 and a.goalSeqs[1] == 1 and b.goalSeqs[3] == 1)
grid.footballGoal(ctxt(1), aId, 1, 101, "football", 1, reusedEpoch)
grid.footballGoal(ctxt(3), bId, 1, 201, "football", 1, b.ballEpoch)
check("repeated goal sequence is rejected after the pause even with the current epoch",
    a.score[2] == 1 and b.score[2] == 1 and not a.goalPauseUntil and not b.goalPauseUntil)
grid.footballGoal(ctxt(2), aId, 1, 101, "football", 1, reusedEpoch - 1)
check("stale goal epoch is rejected even when the network VID is unchanged", a.score[2] == 1)
grid.footballGoal(ctxt(2), aId, 1, 101, "football", 1, reusedEpoch)
check("second goal with the same owner and network VID needs no new identity acknowledgement",
    a.score[2] == 2 and a.lastGoal.vid == 101 and a.ballEpoch == reusedEpoch + 1)

grid.footballLeave(ctxt(1), aId)
check("active match owner leave hands ownership to a participant in session A",
    a.state == "PLAY" and a.participants[1] == nil and a.ballSpawnerID ~= 1 and a.participants[a.ballSpawnerID] ~= nil)
check("owner handoff clears the previous ball identity", a.ball == nil and a.ballId == nil)
currentTime = currentTime + 3
grid.onSlowUpdate()
grid.footballGoal(ctxt(a.ballSpawnerID), aId, 1, 101, "football", 2, a.ballEpoch)
check("new owner cannot score with the old owner's network vehicle", a.score[2] == 2)
env.services_players.players[1] = nil
local newOwner = a.ballSpawnerID
env.services_players.players[newOwner] = { playerID = newOwner, vehicles = Table() }
env.services_players.players[newOwner].vehicles[1] = { vid = 101, jbeam = "ball" }
grid.footballBallIdentity(ctxt(newOwner), aId, a.ballEpoch - 1, 101, "football")
check("old-epoch identity is rejected after PLAY owner handoff even with reused VID",
    a.ballId == nil and a.oobBallVID == nil)
grid.footballBallIdentity(ctxt(newOwner), aId, a.ballEpoch, 101, "football")
check("current identity from new PLAY owner binds the reused VID",
    a.ball and a.ball.vid == 101 and a.oobBallVID == 101)
check("owner leave in session A leaves session B state and score untouched",
    grid.sessions[bId] == b and b.state == "PLAY" and b.score[2] == 1 and
    b.participants[3] ~= nil and b.participants[4] ~= nil and b.ballSpawnerID == 3)

local avalancheBounds = { minX = 90, maxX = 110, minY = -10, maxY = 10, minZ = -5, maxZ = 10 }
check("Football reports an active reservation through the Avalanche bounds API",
    grid.conflictsWithArenaBounds(avalancheBounds))
grid.footballCancel(ctxt(a.starterID), aId)
check("cleanup removes only the requested active session", grid.sessions[aId] == nil and grid.sessions[bId] == b and b.state == "PLAY")
check("cleanup cancels only session A's timers",
    removedTaskKeys["BJFootballGrid-" .. a.id .. "-gridTimeout"] == true and
    taskKeys["BJFootballGrid-" .. b.id .. "-gridTimeout"] ~= nil)

check("removed arena remains reserved while the mode ball drains", grid.footballStart(ctxt(5), 1) == nil)
check("Avalanche bounds query still sees the removed Football session during drain",
    grid.conflictsWithArenaBounds(avalancheBounds))
currentTime = currentTime + 5
check("the same Avalanche bounds are clear at drain expiry", not grid.conflictsWithArenaBounds(avalancheBounds))
local reusedId = grid.footballStart(ctxt(5), 1)
check("cleaned Football arena becomes available while another match is active", reusedId ~= nil and grid.sessions[bId] == b)
grid.footballCancel(ctxt(5), reusedId)
b.state = "FINISHED"
local finishedId = grid.footballStart(ctxt(5), 2)
check("retained finished results do not reserve an arena", finishedId ~= nil and grid.sessions[finishedId] ~= nil)
check("finished result and new live session remain separately keyed",
    grid.sessions[bId] == b and grid.sessions[finishedId] ~= b)

-- Model the other grids at Football's existing entry points and use the real overlap calculation.
env.services_avalancheGrid = {
    conflictsWithArenaBounds = function(bounds)
        return env.utils_activityBounds.overlaps(bounds, avalancheBounds)
    end,
    findSessionByParticipant = function(id) return id == 7 and {} or nil end,
}
env.services_escortGrid = {
    findSessionByParticipant = function(id) return id == 8 and {} or nil end,
}
local _, occupiedReason = grid.footballStart(ctxt(9), 1)
local _, avalancheReason = grid.footballStart(ctxt(7), 1)
local _, escortReason = grid.footballStart(ctxt(8), 1)
check("Football start distinguishes overlap and existing Avalanche/Escort participation",
    occupiedReason == "arenaOverlap" and avalancheReason == "inAvalancheSession" and escortReason == "inEscortSession")
grid.footballJoin(ctxt(7), finishedId)
grid.footballJoin(ctxt(8), finishedId)
check("Football join rejects participants from Avalanche or Escort",
    not grid.sessions[finishedId].participants[7] and not grid.sessions[finishedId].participants[8])
grid.footballJoin(ctxt(9), finishedId)
check("free player can still join the reserved Football lobby", grid.sessions[finishedId].participants[9] ~= nil)

grid.onMapChanged()
env.services_avalancheGrid, env.services_escortGrid = nil, nil

-- Start a real countdown, replace its owner before kickoff, and reuse the network VID.
local kickoffId = grid.footballStart(ctxt(10), 1)
local kickoff = grid.sessions[kickoffId]
for id = 11, 13 do grid.footballJoin(ctxt(id), kickoffId) end
grid.beginCountdown(kickoff)
local epoch = kickoff.ballEpoch
local vid = 301
for id = 10, 11 do
    env.services_players.players[id] = { playerID = id, vehicles = Table() }
end
env.services_players.players[10].vehicles[1] = { vid = vid, jbeam = "ball" }
grid.footballBallReady(ctxt(10), kickoffId, epoch, vid, "football")
check("opening countdown accepts the designated owner's ACK", kickoff.ball and kickoff.ball.vid == vid)
grid.onPlayerDisconnect(10)
env.services_players.players[10] = nil
env.services_players.players[11].vehicles[1] = { vid = vid, jbeam = "ball" }
local replacement = kickoff.participants[11]
grid.footballBallReady(ctxt(10), kickoffId, epoch, vid, "football")
grid.footballBallReady(ctxt(11), kickoffId, epoch - 1, vid, "football")
check("former owner and old-epoch ACKs cannot bind the replacement during countdown",
    kickoff.ballSpawnerID == 11 and kickoff.ballId == nil and not replacement.ballReadyEpoch)
taskKeys["BJFootballGrid-" .. kickoffId .. "-countdown"]()
check("countdown stays closed after stale ACKs", kickoff.countdownElapsed and kickoff.state == "COUNTDOWN")
for id = 11, 13 do grid.footballBallReady(ctxt(id), kickoffId, epoch, vid, "football") end
check("current-epoch ACKs for the reused VID unlock kickoff",
    kickoff.state == "PLAY" and kickoff.ball.vid == vid and replacement.ballReadyEpoch == epoch)

print(string.format("PASS football multi-session isolation %d/%d", checks, checks))
