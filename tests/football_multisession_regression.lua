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
        getArenas = function()
            local list = {}
            for _, item in pairs(arenas) do list[#list + 1] = item end
            table.sort(list, function(x, y) return x.id < y.id end)
            return list
        end,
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
        sendToPlayer = function(target, event, payload, extra, extra2)
            messages[#messages + 1] = {
                target = target, event = event, payload = payload,
                extra = extra, extra2 = extra2,
            }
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

local function lastMessage(event, target)
    for i = #messages, 1, -1 do
        local m = messages[i]
        if m.event == event and (target == nil or m.target == target) then return m end
    end
end

local function availById(list)
    assert(type(list) == "table", "arenaAvailability must be a table")
    local map = {}
    for i, entry in ipairs(list) do
        assert(type(entry) == "table" and entry.arenaId ~= nil,
            "arenaAvailability must be an explicit array of {arenaId, available, reason}")
        map[tostring(entry.arenaId)] = entry
    end
    assert(#list > 0 or next(list) == nil, "arenaAvailability must not have non-array keys")
    return map
end

local aId = grid.footballStart(ctxt(1), 1, { goalCollision = true })
local a = grid.sessions[aId]
check("first arena creates a session", a ~= nil and a.arena.id == 1)
do
    local listMsg = lastMessage("footballSessionsList", "all")
    local rawAvail = listMsg and listMsg.extra
    local avail = availById(rawAvail)
    check("footballSessionsList sends explicit arenaAvailability array after start",
        type(rawAvail) == "table" and #rawAvail == 5
            and avail["1"] and avail["1"].available == false and avail["1"].reason == "occupied"
            and avail["2"] and avail["2"].available == true and avail["2"].reason == nil
            and avail["3"] and avail["3"].available == false and avail["3"].reason == "overlap"
            and avail["4"] and avail["4"].available == false and avail["4"].reason == "unknownBounds"
            and avail["5"] and avail["5"].available == false and avail["5"].reason == "unknownBounds")
end
grid.footballJoin(ctxt(2), aId)
check("first session has its own two-player roster", a.participants[1] ~= nil and a.participants[2] ~= nil)
grid.footballJoin(ctxt(5), aId)
grid.footballJoin(ctxt(6), aId)
check("session A can retain a full roster for active owner-leave coverage",
    a.participants:length() == 4 and a.participants[5] ~= nil and a.participants[6] ~= nil)

local blockedId, blockedReason = grid.footballStart(ctxt(3), 1)
check("same physical arena cannot host a second live session",
    blockedId == nil and blockedReason == "arenaOccupied" and grid.sessions:length() == 1)

local overlapId, overlapReason = grid.footballStart(ctxt(3), 3)
check("different id with overlapping rotated bounds is rejected with arenaOverlap",
    overlapId == nil and overlapReason == "arenaOverlap")
local noBoundsId, noBoundsReason = grid.footballStart(ctxt(3), 4)
check("legacy arena without bounds cannot coexist and reports arenaUnknownBounds",
    noBoundsId == nil and noBoundsReason == "arenaUnknownBounds")

local solidPropId, solidPropReason = grid.footballStart(ctxt(3), 5)
check("arena with solid props of uncertified footprint reports arenaUnknownBounds",
    solidPropId == nil and solidPropReason == "arenaUnknownBounds")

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

local drainId, drainReason = grid.footballStart(ctxt(5), 1)
check("removed arena remains reserved while the mode ball drains with arenaDraining reason",
    drainId == nil and drainReason == "arenaDraining")
do
    local avail = availById(lastMessage("footballSessionsList", "all").extra)
    check("arenaAvailability reports draining during BALL_DRAIN_SECONDS",
        avail["1"].available == false and avail["1"].reason == "draining")
end
check("Avalanche bounds query still sees the removed Football session during drain",
    grid.conflictsWithArenaBounds(avalancheBounds))
local avalancheRefreshCount = 0
env.services_avalancheGrid = {
    conflictsWithArenaBounds = function() return false end,
    findSessionByParticipant = function() return nil end,
    refreshLobbies = function() avalancheRefreshCount = avalancheRefreshCount + 1 end,
}
currentTime = currentTime + 5
-- Event ordering: read/check functions called AFTER expiry but BEFORE onSlowUpdate must NOT mutate
-- drainingArenas, otherwise onSlowUpdate would skip the broadcast and Avalanche notification.
check("the same Avalanche bounds are clear at drain expiry", not grid.conflictsWithArenaBounds(avalancheBounds))
grid.footballSessionsRequest(ctxt(1))
do
    local reqMsg = lastMessage("footballSessionsList", 1)
    check("targeted request sees arena 1 available after drain expiry",
        availById(reqMsg.extra)["1"].available == true)
    check("targeted request and bounds check before onSlowUpdate did not notify Avalanche yet",
        avalancheRefreshCount == 0)
end
local msgCountBeforeExpiry = #messages
grid.onSlowUpdate()
do
    local listMsg = lastMessage("footballSessionsList", "all")
    local avail = availById(listMsg.extra)
    check("onSlowUpdate broadcasts updated arenaAvailability and notifies Avalanche even after prior checks",
        #messages > msgCountBeforeExpiry and avail["1"].available == true
            and avail["1"].reason == nil and avalancheRefreshCount == 1)
end
env.services_avalancheGrid = nil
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

-- Cross-mode separation: bundled Derby/Parking/Dock (Z <= 146) vs Avalanche slots (Z: 200..900).
grid.onMapChanged()
local savedArenas = arenas
arenas = {
    [1] = {
        id = 1, name = "Derby", enabled = true, ballModel = "ball", ballConfig = "ball",
        ballSpawn = { x = 320.5, y = 79.5, z = 116 }, goals = { { x = 1 }, { x = 2 } },
        teamSpawns = { { { x = 320, y = 80, z = 116 } }, { { x = 320, y = 79, z = 116 } } },
        defaults = table.deepcopy(baseDefaults), vehiclePresetId = 1, props = {},
        bounds = { center = { x = 320.5, y = 79.5, z = 116 }, width = 240, length = 93, height = 30, yaw = 37.167957251177 },
    },
    [2] = {
        id = 2, name = "Parking", enabled = true, ballModel = "ball", ballConfig = "ball",
        ballSpawn = { x = -18.62, y = 608.75, z = 73.94 }, goals = { { x = 1 }, { x = 2 } },
        teamSpawns = { { { x = -18, y = 609, z = 74 } }, { { x = -18, y = 608, z = 74 } } },
        defaults = table.deepcopy(baseDefaults), vehiclePresetId = 1, props = {},
        bounds = { center = { x = -18.62, y = 608.75, z = 73.94 }, width = 90, length = 53, height = 30, yaw = 270.40368602628 },
    },
    [3] = {
        id = 3, name = "Dock", enabled = true, ballModel = "ball", ballConfig = "ball",
        ballSpawn = { x = -411, y = 2143, z = 76 }, goals = { { x = 1 }, { x = 2 } },
        teamSpawns = { { { x = -411, y = 2144, z = 76 } }, { { x = -411, y = 2142, z = 76 } } },
        defaults = table.deepcopy(baseDefaults), vehiclePresetId = 1, props = {},
        bounds = { center = { x = -411, y = 2143, z = 76 }, width = 102, length = 32, height = 19, yaw = 166.5 },
    },
    [4] = {
        id = 4, name = "CustomUnknown", enabled = true, ballModel = "ball", ballConfig = "ball",
        ballSpawn = { x = 5000, y = 5000, z = 10 }, goals = { { x = 1 }, { x = 2 } },
        teamSpawns = { { { x = 5000, y = 5001, z = 10 } }, { { x = 5000, y = 4999, z = 10 } } },
        defaults = table.deepcopy(baseDefaults), vehiclePresetId = 1, bounds = nil,
    },
}
local avSlot1 = { minX = -1000, maxX = 1400, minY = -1300, maxY = 1400, minZ = 200, maxZ = 900 }
local avSlot2 = { minX = 1600, maxX = 4000, minY = -1300, maxY = 1400, minZ = 200, maxZ = 900 }
env.services_avalancheGrid = {
    conflictsWithArenaBounds = function(bounds)
        return env.utils_activityBounds.overlaps(bounds, avSlot1)
            or env.utils_activityBounds.overlaps(bounds, avSlot2)
    end,
    findSessionByParticipant = function() return nil end,
}
local derbyId = grid.footballStart(ctxt(20), 1)
local parkingId = grid.footballStart(ctxt(21), 2)
local dockId = grid.footballStart(ctxt(22), 3)
check("all three bundled Football arenas coexist alongside two active Avalanche slots",
    derbyId ~= nil and parkingId ~= nil and dockId ~= nil)
check("bundled Football arenas (Z <= 146) do not conflict with Avalanche slots (Z: 200..900)",
    not grid.conflictsWithArenaBounds(avSlot1) and not grid.conflictsWithArenaBounds(avSlot2))
local customId, customReason = grid.footballStart(ctxt(23), 4)
check("custom arena with nil bounds is fail-safe blocked by Avalanche with unknownBounds reason",
    customId == nil and customReason == "arenaUnknownBounds")
-- Confirm the reverse case: unknown-bounds Football arena still fail-safe blocks Avalanche.
env.services_avalancheGrid = nil
grid.onMapChanged()
local activeUnknownId = grid.footballStart(ctxt(24), 4)
check("custom nil-bounds Football arena can start alone and fail-safe blocks Avalanche queries",
    activeUnknownId ~= nil and grid.conflictsWithArenaBounds(avSlot1) and grid.conflictsWithArenaBounds(avSlot2))
-- Confirm known overlap is not downgraded to unknownBounds on the SAME candidate arena
-- when both a known overlapping active session and an unknown-bounds active session exist.
env.services_football.getArenas = function() return savedArenas end
arenas = savedArenas
grid.onMapChanged()
local sOverlap = grid.footballStart(ctxt(30), 1) -- arena 1 at x=100 (valid bounds, overlaps arena 3)
local sUnknown = grid.footballStart(ctxt(31), 4) -- wait: blocked by arena 1 unless started together?
check("arena 1 starts for overlap priority check", sOverlap ~= nil and sUnknown == nil)
-- Insert an active unknown-bounds session directly alongside arena 1 to test priority on candidate arena 3.
grid.sessions["unknown-live"] = {
    id = "unknown-live", starterID = 31, state = "PLAY", createdAt = currentTime,
    participants = Table(), maxParticipants = 2, score = { 0, 0 }, ballEpoch = 1, settings = {},
    arena = table.deepcopy(arenas[4]),
}
local availPriority = availById(grid.buildArenaAvailability())
check("same candidate arena 3 keeps overlap priority over simultaneous unknownBounds session",
    availPriority["3"].reason == "overlap")
grid.sessions["unknown-live"] = nil
-- Also verify reverse case: when only the unknown-bounds session is active, arena 3 reports unknownBounds.
grid.onMapChanged()
local sOnlyUnknown = grid.footballStart(ctxt(31), 4)
check("unknown-bounds arena 4 starts alone", sOnlyUnknown ~= nil)
local availOnlyUnknown = availById(grid.buildArenaAvailability())
check("candidate arena 3 reports unknownBounds when only unknown-bounds session is active",
    availOnlyUnknown["3"].reason == "unknownBounds")
-- Verify arena save/delete in services/football.lua refreshes Football and Avalanche availability.
do
    local oldTrim = string.trim
    string.trim = function(s) return (tostring(s):gsub("^%s+", ""):gsub("%s+$", "")) end
    local svcPath = testsDir .. "/../BeamJoyServer/services/football.lua"
    local savedListCount, avalancheSvcRefresh = 0, 0
    local svcEnv = setmetatable({
        table = setmetatable({ isArray = function(t) return type(t) == "table" and (#t > 0 or next(t) == nil) end }, { __index = table }),
        BJ_PERMISSIONS = { EditFootballArenas = "EditFootballArenas" },
        services_permissions = { hasAllPermissions = function() return true end },
        services_lang = { get = function(k) return k end },
        services_core = { getCurrentMap = function() return "west_coast_usa" end },
        services_players = { players = Table() },
        services_vehiclePresets = { getById = function(id) return { id = id, name = "p", entries = { "car" } } end },
        services_props = { sanitize = function(p) return p end },
        dao_activity = { save = function() end, get = function() return {} end },
        dao_bundled = { listMapsForType = function() return {} end },
        communications_tx = { ALL_PLAYERS = "all", sendToPlayer = function() end },
        communications_rx = { addHandler = function() end },
        services_footballGrid = {
            pushSessionsList = function()
                savedListCount = savedListCount + 1
                grid.pushSessionsList()
            end,
        },
        services_avalancheGrid = {
            refreshLobbies = function() avalancheSvcRefresh = avalancheSvcRefresh + 1 end,
        },
        LogInfo = function() end, LogWarn = function() end, LogError = function(m) error(m) end,
    }, { __index = _G })
    local footballSaveHandler, footballDeleteHandler
    svcEnv.communications_rx.addHandler = function(name, fn)
        if name == "footballArenaSave" then footballSaveHandler = fn end
        if name == "footballArenaDelete" then footballDeleteHandler = fn end
    end
    local fChunk, fErr = loadfile(svcPath); assert(fChunk, fErr); setfenv(fChunk, svcEnv)
    local footballSvc = fChunk()
    footballSvc.onInit()
    local function mkArena(id, cx, createNew)
        return {
            id = id, createNew = createNew, name = "A" .. tostring(id or "new"), enabled = true,
            ballModel = "ball", ballConfig = "ball",
            vehiclePresetId = 1,
            ballSpawn = { pos = { x = cx, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 } },
            goals = {
                { pos = { x = cx - 5, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
                { pos = { x = cx + 5, y = 0, z = 0 }, dir = { x = -1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
            },
            teamSpawns = {
                { { pos = { x = cx - 3, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 } } },
                { { pos = { x = cx + 3, y = 0, z = 0 }, dir = { x = -1, y = 0, z = 0 } } },
            },
            bounds = { center = { x = cx, y = 0, z = -5 }, width = 30, length = 30, height = 15, yaw = 0 },
            props = {}, defaults = table.deepcopy(baseDefaults),
        }
    end
    footballSvc.data = { mkArena(1, 100), mkArena(2, 110) }
    env.services_football.getArenas = function() return footballSvc.getArenas() end
    env.services_football.getArena = function(id) return footballSvc.getArena(id) end
    grid.onMapChanged()
    local activeA = grid.footballStart(ctxt(50), 1)
    assert(activeA ~= nil)
    check("overlapping arena 2 initially blocked", availById(grid.buildArenaAvailability())["2"].reason == "overlap")
    local beforeSave = savedListCount
    -- Move arena 2 away from arena 1.
    footballSaveHandler(ctxt(0), mkArena(2, 500))
    local afterMoveAvail = availById(lastMessage("footballSessionsList", "all").extra)
    check("saving moved arena 2 broadcasts availability=true and refreshes Avalanche",
        savedListCount == beforeSave + 1 and avalancheSvcRefresh == 1
            and afterMoveAvail["2"] and afterMoveAvail["2"].available == true)
    -- Create new arena 3 overlapping arena 1.
    footballSaveHandler(ctxt(0), mkArena(nil, 105, true))
    local afterCreateAvail = availById(lastMessage("footballSessionsList", "all").extra)
    check("creating overlapping arena 3 broadcasts overlap immediately",
        savedListCount == beforeSave + 2 and avalancheSvcRefresh == 2
            and afterCreateAvail["3"] and afterCreateAvail["3"].reason == "overlap")
    -- Delete arena 3.
    footballDeleteHandler(ctxt(0), 3)
    local afterDeleteAvail = availById(lastMessage("footballSessionsList", "all").extra)
    check("deleting arena 3 broadcasts updated availability without arena 3",
        savedListCount == beforeSave + 3 and avalancheSvcRefresh == 3 and afterDeleteAvail["3"] == nil)
    env.services_football.getArenas = function() return savedArenas end
    env.services_football.getArena = function(id) return savedArenas[tonumber(id)] end
    string.trim = oldTrim
end
-- Verify real client Lua bridge normalizes sequential (1,2) and sparse (1,5) inputs to explicit arrays.
do
    local clientFbPath = testsDir .. "/../BeamJoyClient/lua/ge/extensions/beamjoy/football.lua"
    local commHandlers, uiSent = {}, {}
    local cEnv = setmetatable({
        beamjoy_communications = {
            addHandler = function(name, fn) commHandlers[name] = fn end,
            send = function() end,
        },
        beamjoy_communications_ui = {
            addHandler = function() end,
            send = function(name, payload) uiSent[#uiSent + 1] = { name = name, payload = payload } end,
        },
        beamjoy_vehicles = {},
        extensions = { hook = function() end },
    }, { __index = _G })
    local cChunk, cErr = loadfile(clientFbPath); assert(cChunk, cErr); setfenv(cChunk, cEnv)
    local clientFb = cChunk()
    clientFb.onInit()
    -- Simulate rx.lua having coerced string keys "1", "2" into numeric keys 1, 2.
    commHandlers.footballSessionsList({}, {
        [1] = { arenaId = 1, available = false, reason = "occupied" },
        [2] = { arenaId = 2, available = true },
    })
    local seqSent = uiSent[#uiSent]
    check("client bridge emits explicit 1-based array for sequential IDs 1 and 2",
        seqSent.name == "BJFootballArenaAvailability" and #seqSent.payload == 2
            and seqSent.payload[1].arenaId == 1 and seqSent.payload[1].available == false
            and seqSent.payload[1].reason == "occupied"
            and seqSent.payload[2].arenaId == 2 and seqSent.payload[2].available == true)
    -- Sparse IDs 1 and 5.
    commHandlers.footballSessionsList({}, {
        [1] = { arenaId = 1, available = false, reason = "occupied" },
        [5] = { arenaId = 5, available = true },
    })
    local sparseSent = uiSent[#uiSent]
    check("client bridge emits explicit 1-based array for sparse IDs 1 and 5",
        sparseSent.name == "BJFootballArenaAvailability" and #sparseSent.payload == 2
            and sparseSent.payload[1].arenaId == 1 and sparseSent.payload[1].available == false
            and sparseSent.payload[2].arenaId == 5 and sparseSent.payload[2].available == true)
end
-- Verify toast localization uses services_lang.get with key lookup.
-- Place mocked Avalanche conflict far from arena 1 (so arena 1 can start), overlapping arena 4 (unknownBounds).
env.services_avalancheGrid = {
    conflictsWithArenaBounds = function(bounds)
        return env.utils_activityBounds.overlaps(bounds, avSlot1)
    end,
    findSessionByParticipant = function() return nil end,
}
grid.onMapChanged()
local lastToast
env.services_lang = { get = function(key, lang) return lang .. ":" .. key end }
local toastOrig = env.communications_tx.sendToPlayer
env.communications_tx.sendToPlayer = function(target, event, payload, extra, extra2)
    if event == "toast" then lastToast = extra end
    return toastOrig(target, event, payload, extra, extra2)
end
local tStart = grid.footballStart(ctxt(40), 1)
assert(tStart ~= nil)
local _, rOcc = grid.footballStart(ctxt(41), 1)
check("localized server toast is sent for arenaOccupied",
    rOcc == "arenaOccupied" and lastToast == "en-US:football.error.arenaOccupied")
local _, rUnk = grid.footballStart(ctxt(41), 4)
check("localized server toast is sent for arenaUnknownBounds",
    rUnk == "arenaUnknownBounds" and lastToast == "en-US:football.error.arenaUnknownBounds")
env.communications_tx.sendToPlayer = toastOrig
env.services_avalancheGrid = nil

print(string.format("PASS football multi-session isolation %d/%d", checks, checks))
