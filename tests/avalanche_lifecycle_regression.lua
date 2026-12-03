-- Avalanche server lifecycle regressions. Run from the repository root:
--   luajit tests/avalanche_lifecycle_regression.lua
local scheduled, sent, players = {}, {}, {}
local nextUUID = 0

table.deepcopy = table.deepcopy or function(value, seen)
    if type(value) ~= "table" then return value end
    seen = seen or {}
    if seen[value] then return seen[value] end
    local out = {}
    seen[value] = out
    for key, item in pairs(value) do out[table.deepcopy(key, seen)] = table.deepcopy(item, seen) end
    return setmetatable(out, getmetatable(value))
end

services_core = { getCurrentMap = function() return "west_coast_usa" end }
dao_activity = { get = function() return nil end }
services_players = {
    players = {
        find = function(_, predicate)
            for _, player in ipairs(players) do if predicate(player) then return player end end
        end,
    },
}
communications_tx = {
    ALL_PLAYERS = "all",
    sendToPlayer = function(target, event, payload)
        sent[#sent + 1] = { target = target, event = event, payload = payload }
    end,
}
local handlers = {}
communications_rx = { addHandler = function(name, handler) handlers[name] = handler end }
services_permissions = { hasAllPermissions = function() return true end }
BJ_PERMISSIONS = { EditAvalancheArenas = "EditAvalancheArenas" }
utils_async = { delayTask = function(callback) scheduled[#scheduled + 1] = callback end }
UUID = function() nextUUID = nextUUID + 1; return "avalanche-test-" .. nextUUID end

for id = 1, 4 do
    players[#players + 1] = {
        playerID = id,
        vehicles = { [100 + id] = { vehicleID = 100 + id, jbeam = "pickup" } },
    }
end

local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
local servicesDir = testsDir .. "/../BeamJoyServer/services/"
services_avalancheGrid = dofile(servicesDir .. "avalancheGrid.lua")
local service = dofile(servicesDir .. "avalanche.lua")
local grid = services_avalancheGrid

local function context(id)
    return { senderID = id, sender = { playerName = "Player " .. id }, time = os.time() }
end
local function state()
    for i = #sent, 1, -1 do
        if sent[i].event == "avalancheState" then return sent[i].payload end
    end
end
local function check(label, condition)
    assert(condition, "FAIL " .. label)
    print("PASS " .. label)
end
local function playerStatus(snapshot, id)
    for _, participant in ipairs(snapshot.participants or {}) do
        if participant.playerID == id then return participant.status end
    end
end
local function beginRound(id, sessionId, readyIDs)
    handlers.avalancheStart(context(id))
    local snapshot = state()
    check("host starts countdown", snapshot.phase == "COUNTDOWN")
    handlers.avalanchePropsReady(context(id), sessionId, snapshot.round, true)
    for _, readyID in ipairs(readyIDs or { id }) do
        handlers.avalancheStartReady(context(readyID), sessionId, snapshot.round)
    end
    return #scheduled, snapshot.round
end
local function finishCountdown(taskIndex)
    scheduled[taskIndex]()
end
local function startRound(id, sessionId)
    local taskIndex, round = beginRound(id, sessionId)
    finishCountdown(taskIndex)
    return round
end

grid.onInit()
service.onInit()
handlers.avalancheCreate(context(1), "Bumps")
local sessionId = state().sessionId
handlers.avalancheJoin(context(2), sessionId)
handlers.avalancheJoin(context(3), sessionId)

-- Regression: a stale countdown callback from the old host must not activate the replacement round.
local oldTask, oldRound = beginRound(1, sessionId)
handlers.avalancheLeave(context(1))
local afterCountdownLeave = state()
check("host leave during countdown returns to lobby", afterCountdownLeave.phase == "LOBBY")
check("countdown host leave promotes host", afterCountdownLeave.hostID == 2)
check("countdown host leave waits for replacement props", not afterCountdownLeave.propsReady
    and playerStatus(afterCountdownLeave, 2) == "WAITING")

local newTask, newRound = beginRound(2, sessionId)
check("replacement countdown gets a new round generation", newRound == oldRound + 1)
finishCountdown(oldTask)
check("stale callback leaves replacement countdown intact",
    state().phase == "COUNTDOWN" and state().round == newRound and state().propsReady)
finishCountdown(newTask)
check("current callback activates replacement round", state().phase == "ACTIVE")

handlers.avalancheLeave(context(2))
local afterLeave = state()
check("host leave during active round returns to lobby", afterLeave.phase == "LOBBY")
check("active host leave promotes remaining participant", afterLeave.hostID == 3)
check("host leave releases prop ownership", afterLeave.propOwnerID == false and not afterLeave.propsReady)
check("host leave resets participant state", playerStatus(afterLeave, 3) == "WAITING")
check("left host removed from lobby", playerStatus(afterLeave, 2) == nil)

local currentRound = startRound(3, sessionId)
check("promoted host can start next round", state().phase == "ACTIVE")
handlers.avalancheFinish(context(3), sessionId, newRound, 1200)
check("stale finish leaves the replacement round active", state().phase == "ACTIVE")
handlers.avalancheFinish(context(3), sessionId, currentRound, 1200)
check("finish records winner and results", state().phase == "RESULTS"
    and state().winner and state().winner.playerID == 3 and state().winnerTimeMs == 1200)
handlers.avalancheLeave(context(3))
check("last participant leave clears session", state().active == false and state().phase == "INACTIVE")

handlers.avalancheCreate(context(3), "Straight Up")
local disconnectSession = state().sessionId
handlers.avalancheJoin(context(4), disconnectSession)
startRound(3, disconnectSession)
check("disconnect scenario reaches active round", state().phase == "ACTIVE")
grid.onPlayerDisconnect(3)
local afterDisconnect = state()
check("host disconnect during active round returns to lobby", afterDisconnect.phase == "LOBBY")
check("disconnect promotes remaining participant", afterDisconnect.hostID == 4)
check("disconnect resets props and racer state", afterDisconnect.propOwnerID == false
    and not afterDisconnect.propsReady and playerStatus(afterDisconnect, 4) == "WAITING")

handlers.avalancheJoin(context(1), disconnectSession)
handlers.avalancheJoin(context(2), disconnectSession)
handlers.avalancheStart(context(4))
local placementRound = state().round
check("slot follows the initial sorted start grid", state().participants[2].startSlot == 2)
handlers.avalancheLeave(context(1))
check("non-host departure preserves remaining start slots",
    state().startCount == 3 and state().participants[1].playerID == 2 and state().participants[1].startSlot == 2)
handlers.avalanchePropsReady(context(4), disconnectSession, placementRound, true)
handlers.avalancheStartReady(context(2), disconnectSession, placementRound - 1)
handlers.avalancheStartReady(context(4), disconnectSession, placementRound)
finishCountdown(#scheduled)
check("unplaced racer is excluded from active round", state().phase == "ACTIVE"
    and playerStatus(state(), 2) == "WAITING" and playerStatus(state(), 4) == "RACING")
handlers.avalancheFinish(context(2), disconnectSession, placementRound, 200)
check("unplaced participant cannot finish", state().phase == "ACTIVE")

local nextRound = placementRound + 1
handlers.avalancheFinish(context(4), disconnectSession, placementRound, 250)
handlers.avalancheStart(context(4))
handlers.avalanchePropsReady(context(4), disconnectSession, nextRound, true)
handlers.avalancheStartReady(context(2), disconnectSession, nextRound)
finishCountdown(#scheduled)
check("unplaced host can own props while a guest races", state().phase == "ACTIVE"
    and playerStatus(state(), 2) == "RACING" and playerStatus(state(), 4) == "WAITING")
grid.onPlayerDisconnect(2)
check("last racing participant departure resets the round", state().phase == "LOBBY"
    and state().hostID == 4 and not state().propsReady and state().propOwnerID == false)

service.onMapChanged()
check("map change clears session", state().active == false and state().phase == "INACTIVE")
print("All Avalanche lifecycle regression checks passed.")
