-- SPDX-License-Identifier: GPL-3.0-only
local clock, messages, rx, input, native, raw = 10, {}, {}, {}, {}, {}
GetCurrentTime = function() return clock end
utils_json = { parse = function(str) return input[str] end, stringifyRaw = function() return "[]" end }
communications_rx = { addHandler = function(event, callback) rx[event] = callback end }
communications_tx = {
    ALL_PLAYERS = -1,
    sendToPlayer = function(pid, event, ...) messages[#messages + 1] = { pid, event, ... } end,
}
MP = {
    RegisterEvent = function() end, TriggerClientEvent = function() end,
    CreateTimer = function() return { GetCurrent = function() return clock end } end,
    GetPlayerName = function(pid) return tostring(pid) end,
    GetPlayerVehicles = function(pid) return native[pid] end,
    GetPositionRaw = function(pid, vid)
        return raw[pid][vid], raw[pid][vid] and "" or "unavailable"
    end,
}

local vehicleList = { __index = { filter = function(list, predicate)
    local count = 0
    for _, veh in pairs(list) do if predicate(veh) then count = count + 1 end end
    return { length = function() return count end }
end } }
services_groups = { data = { { vehicleCap = 1 } }, getGroupIndex = function() return 1 end }
services_players = { players = {}, publicView = function(player) return player end }
local traffic = { enabled = true, backend = "ghost", ghostMaxRealVehicles = 3, ghostRealPoolSize = 3 }
services_config = { data = { Traffic = traffic } }
services_vehicles = dofile("BeamJoyServer/services/vehicles.lua")
services_ghostTrafficPool = dofile("BeamJoyServer/services/ghostTrafficPool.lua")
services_ghostTraffic = dofile("BeamJoyServer/services/ghostTraffic.lua")
services_vehicles.onInit()
services_ghostTrafficPool.onInit()
services_ghostTraffic.onInit()
local ghosts = services_ghostTraffic.getSnapshot

local function last(event, pid)
    for i = #messages, 1, -1 do
        if messages[i][2] == event and (not pid or messages[i][1] == pid) then return messages[i] end
    end
end
local function count(event)
    local n = 0
    for _, m in ipairs(messages) do if m[2] == event then n = n + 1 end end
    return n
end
local function available(expected, pid)
    local message = last("ghostTrafficPoolAvailability", pid)
    assert(message and message[4] == expected, "unexpected number of idle pool slots")
end
local function gen()
    local message = last("ghostTrafficState", -1)
    return message[3].generation
end
local function context(pid)
    return { senderID = pid, sender = services_players.players[tostring(pid)] }
end
local function ready(pid, withoutFocus)
    if not context(pid).sender then
        services_players.players[tostring(pid)] = { playerID = pid, playerName = tostring(pid),
            vehicles = setmetatable({ [0] = { isAi = false } }, vehicleList) }
        native[pid], raw[pid] = {}, {}
        if not withoutFocus then raw[pid][0] = { pos = { 10 + pid, 10, 10 } } end
    end
    rx.clientConnection(context(pid))
end
local function nativeSpawn(pid, vid, plate, model, token)
    input["{}"] = { vid = 100 + vid, pid = pid, jbm = model or "simple_traffic",
        vcf = { parts = {}, licenseName = plate, beamjoyGhostTrafficSpawn = token } }
    local accepted = services_vehicles.onVehicleSpawn(pid, vid, "{}") ~= 1
    if accepted then native[pid][vid] = "{}" end
    return accepted
end
local requestId = 0
local function requestSpawn(pid, cfgIdx, generation)
    requestId = requestId + 1
    rx.ghostTrafficPoolRequestSpawn(context(pid), generation or gen(), requestId, cfgIdx)
    local reply = last("ghostTrafficPoolSpawnPermit", pid)
    if reply and reply[4] == requestId then return reply[5] end
end
local function spawnPool(pid, vid, model, cfgIdx)
    local token = requestSpawn(pid, cfgIdx or 1)
    return token ~= nil and nativeSpawn(pid, vid, "5KX 924", model, token)
end
local function delete(pid, vid)
    native[pid][vid] = nil
    services_vehicles.onVehicleDeleted(pid, vid)
end
local function register(pid, vid, generation, cfgIdx)
    rx.ghostTrafficPoolRegister(context(pid), generation or gen(), vid, cfgIdx)
end
local function snapshot(rows, seq)
    input.snap = { gen(), seq, 1, 1, rows }
    _BJGhostTrafficSnapshot(last("ghostTrafficHostAssign")[1], "snap")
end
local function at(x, y) return { pos = { x, y, 10 }, vel = { 12, 0, 0 }, rot = { 0, 0, 1, 0 } } end
local function advance(seconds)
    clock = clock + seconds
    local rows = {}
    for _, ghost in pairs(ghosts()) do rows[#rows + 1] = ghost.pose end
    snapshot(rows, clock)
    services_ghostTraffic.onSlowUpdate()
    services_ghostTrafficPool.onUpdate()
end

services_ghostTraffic.onSlowUpdate()
ready(1)
assert(last("ghostTrafficPoolQuota", 1)[4] == 3)
available(0)
assert(not requestSpawn(1, 1, gen() - 1) and not requestSpawn(1, 2))
local expiredPermit = assert(requestSpawn(1, 1))
clock = clock + 20
assert(not nativeSpawn(1, 1, "5KX 924", nil, expiredPermit), "an unused permit expires")
local firstPermit = assert(requestSpawn(1, 1))
assert(not nativeSpawn(1, 1, nil), "ordinary spawn with an empty plate is still subject to vehicleCap")
assert(not nativeSpawn(1, 1, "BJGPOOL"), "the old plate text no longer exempts a spawn from the cap")
assert(not nativeSpawn(1, 1, "5KX 924"), "even the same model and plate cannot claim a pending permit")
assert(not nativeSpawn(1, 1, "5KX 924", "pickup", firstPermit), "permit is restricted to the catalog model")
assert(nativeSpawn(1, 1, "5KX 924", nil, firstPermit))
assert(not nativeSpawn(1, 2, "5KX 924", nil, firstPermit), "a consumed permit cannot admit another native spawn")
assert(spawnPool(1, 2) and spawnPool(1, 3))
assert(context(1).sender.vehicles[1].isAi and not spawnPool(1, 4))
local parked = count("ghostTrafficRealState")
native[1][1] = nil
register(1, 1)
register(1, 2, gen() - 1)
assert(count("ghostTrafficRealState") == parked, "registration requires the current generation and native ownership")
native[1][1] = "{}"
for vid = 1, 3 do register(1, vid) end
assert(last("ghostTrafficRealState", -1)[4].active == false)
available(3)
local availabilityUpdates = count("ghostTrafficPoolAvailability")
register(1, 1)
assert(count("ghostTrafficPoolAvailability") == availabilityUpdates, "re-registering a slot leaves availability unchanged")
ready(2)
assert(last("ghostTrafficPoolQuota", 1)[4] == 3 and last("ghostTrafficPoolQuota", 2)[4] == 0)
available(3, 2)
assert(not spawnPool(2, 1), "the new player uses the existing shared pool")
delete(1, 3)
assert(last("ghostTrafficPoolQuota", 2)[4] == 1)
local secondPermit = assert(requestSpawn(2, 1))
assert(not nativeSpawn(1, 3, "5KX 924", nil, secondPermit), "a permit is scoped to the player who requested it")
assert(nativeSpawn(2, 1, nil, nil, secondPermit), "a permitted spawn does not need a plate in the native packet")
register(2, 1)
assert(not spawnPool(2, 2))
available(3)
ready(2)
available(3, 2)

snapshot({ { 1, 100, 100, 0, 50, 0 }, { 2, 200, 200, 0, 50, 0 },
    { 3, 300, 300, 0, 50, 0 }, { 4, 400, 400, 0, 50, 0 } }, 1)
local promoted = count("ghostTrafficSimPause")
rx.ghostTrafficPromote(context(1), gen(), 1)
local first = last("ghostTrafficRealState", -1)[4]
available(2)
rx.ghostTrafficPromote(context(2), gen(), 1)
assert(ghosts()[1].mode == "PROMOTING" and count("ghostTrafficSimPause") == promoted + 1 and first.ownerPID == 1)
rx.ghostTrafficPromoteAck(context(2), gen(), 1, first.serverVID, first.lease, 10)
assert(ghosts()[1].mode == "PROMOTING", "only the owner can acknowledge")
rx.ghostTrafficPromoteAck(context(1), gen(), 1, first.serverVID, first.lease, 10)
assert(ghosts()[1].mode == "REAL")
rx.ghostTrafficPromote(context(2), gen(), 2)
local second = last("ghostTrafficRealState", -1)[4]
assert(second.ownerPID == 2)
available(1)
rx.ghostTrafficPromote(context(2), gen(), 3)
assert(last("ghostTrafficRealState", -1)[4].ownerPID == 1, "falls back to a nearby owner's idle slot")
available(0)
rx.ghostTrafficPromote(context(1), gen(), 4)
assert(ghosts()[4].mode == "GHOST", "an exhausted pool refuses promotion")
raw[1][1], raw[1][0] = at(10, 10), at(300, 300)
rx.ghostTrafficDemote(context(1), gen(), 1, 999, 999, 0, 0)
assert(ghosts()[1].mode == "REAL", "the second player is still nearby")
advance(2)
assert(ghosts()[1].mode == "REAL" and ghosts()[2].mode == "PROMOTING")
advance(1)
assert(ghosts()[2].mode == "GHOST" and ghosts()[3].mode == "GHOST")
available(2)
local timedOut = last("ghostTrafficRealState", -1)[4]
assert(timedOut.active == false and timedOut.pose and last("ghostTrafficSimResume", 1))
rx.ghostTrafficPromoteAck(context(2), gen(), 2, second.serverVID, second.lease, 10)
assert(ghosts()[2].mode == "GHOST", "late ACK cannot commit a released lock")

raw[2][0] = at(400, 400)
raw[1][1] = at(21, 10)
rx.ghostTrafficDemote(context(1), gen(), 1, 999, 999, 0, 0)
local inactive = last("ghostTrafficRealState", -1)[4]
assert(ghosts()[1].mode == "GHOST" and not inactive.active and inactive.ghostId == 1)
available(3)
assert(inactive.pose[2] == 210 and inactive.pose[4] == 0 and inactive.pose[5] == 120)
assert(last("ghostTrafficSimResume", 1)[4] == 1)
raw[2][0] = at(20, 10)
advance(4)
rx.ghostTrafficPromote(context(2), gen(), 1)
assert(ghosts()[1].mode == "GHOST")
advance(1)
rx.ghostTrafficPromote(context(2), gen(), 1)
local reused = last("ghostTrafficRealState", -1)[4]
assert(ghosts()[1].mode == "PROMOTING" and reused.serverVID == second.serverVID)
rx.ghostTrafficPromoteAck(context(2), gen(), 1, reused.serverVID, reused.lease, 10)
assert(ghosts()[1].mode == "REAL")
raw[2][1] = at(27, 20)
services_ghostTraffic.onPlayerDisconnect(2)
assert(ghosts()[1].mode == "GHOST" and ghosts()[1].pose[2] == 270)
assert(last("ghostTrafficSimResume", 1)[5] == 270 and last("ghostTrafficPoolQuota", 1)[4] == 3)
available(2)

local beforeMap = gen()
services_ghostTraffic.onMapChanged()
assert(gen() > beforeMap and not next(ghosts()))
ready(1)
register(1, 1, beforeMap)
local broadcasts = count("ghostTrafficRealState")
register(1, 1)
assert(count("ghostTrafficRealState") == broadcasts, "a retiring slot cannot register in the new generation")
assert(last("ghostTrafficPoolQuota", 1)[4] == 1, "native cars retiring across the map reset still occupy the cap")
available(0)
delete(1, 1)
delete(1, 2)
assert(last("ghostTrafficPoolQuota", 1)[4] == 3)

for limit = 1, 25 do
    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize = 1, limit
    services_ghostTraffic.settingsChanged()
    ready(2)
    ready(3)
    local sum = 0
    for pid = 1, 3 do
        local q = last("ghostTrafficPoolQuota", pid)
        assert(q[3] == gen())
        sum = sum + q[4]
        for vid = 1, q[4] do assert(spawnPool(pid, vid)) end
        assert(not spawnPool(pid, q[4] + 1))
    end
    assert(sum == limit)
    for pid = 1, 3 do for vid in pairs(native[pid]) do delete(pid, vid) end end
end

-- Player takeover forget: releases active lease and slot without sending active=false to observers.
do
    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize = 1, 1
    services_ghostTraffic.settingsChanged()
    ready(1)
    assert(last("ghostTrafficPoolQuota", 1)[4] == 1)
    assert(spawnPool(1, 1))
    register(1, 1)
    available(1)
    snapshot({ { 50, 100, 100, 0, 50, 0 }, { 51, 150, 100, 0, 50, 0 } }, clock)
    raw[1][0] = at(10, 10)
    rx.ghostTrafficPromote(context(1), gen(), 50)
    local activeSlot = last("ghostTrafficRealState", -1)[4]
    assert(ghosts()[50].mode == "PROMOTING" and activeSlot.serverVID == "1-1")
    rx.ghostTrafficPromoteAck(context(1), gen(), 50, activeSlot.serverVID, activeSlot.lease, 10)
    assert(ghosts()[50].mode == "REAL")
    assert(not spawnPool(1, 2), "limit 1 denies replacement while slot is owned")

    local realStateCount = count("ghostTrafficRealState")
    local resumeCount = count("ghostTrafficSimResume")
    local takenVehicle = context(1).sender.vehicles[1]
    assert(takenVehicle.isAi == true, "owned pool vehicle starts as AI")
    -- Wrong generation or wrong sender must be ignored.
    rx.ghostTrafficPoolForget(context(1), gen() - 1, 1)
    assert(takenVehicle.isAi == true, "stale forget preserves the vehicle's AI flag")
    rx.ghostTrafficPoolForget(context(2), gen(), 1)
    assert(takenVehicle.isAi == true, "foreign forget preserves the vehicle's AI flag")
    assert(services_ghostTrafficPool.ownsVehicle(1, 1) and ghosts()[50].mode == "REAL")

    local group = services_groups.data[1]
    local previousCap = group.vehicleCap
    group.vehicleCap = 2
    assert(nativeSpawn(1, 3, "ordinary"), "car cap has room before takeover")
    local unrelatedAi = context(1).sender.vehicles[3]
    rx.ghostTrafficPoolForget(context(1), gen(), 3)
    assert(unrelatedAi.isAi == true, "forget without a pool slot preserves the vehicle's AI flag")

    -- Owner forgets active slot (player entered it).
    raw[1][1] = at(12, 10)
    rx.ghostTrafficPoolForget(context(1), gen(), 1)
    assert(not services_ghostTrafficPool.ownsVehicle(1, 1), "forget removes slot from pool")
    assert(takenVehicle.isAi == false, "the owner's forget reclassifies the vehicle as personal")
    assert(not nativeSpawn(1, 4, "ordinary", "pickup"), "the taken vehicle fills the second personal slot")
    group.vehicleCap = previousCap
    delete(1, 3)
    assert(ghosts()[50].mode == "GHOST", "forget releases ghost back to GHOST")
    assert(count("ghostTrafficRealState") == realStateCount, "forget must NOT send ghostTrafficRealState(active=false)")
    assert(count("ghostTrafficSimResume") == resumeCount + 1, "forget resumes ghost simulation on host")
    local rem = last("ghostTrafficPoolRemove", -1)
    assert(rem and rem[4] == "1-1" and rem[5] == 50 and rem[7] == true and rem[8] == activeSlot.slotSeq,
        "forget broadcasts ghostTrafficPoolRemove with forgotten=true and slotSeq")
    assert(type(activeSlot.slotSeq) == "number" and activeSlot.slotSeq > 0, "realState carries positive slotSeq")
    available(0)
    assert(spawnPool(1, 2), "replacement spawn allowed immediately after forget under limit=1")
    register(1, 2)
    local secondReg = last("ghostTrafficRealState", -1)[4]
    assert(type(secondReg.slotSeq) == "number" and secondReg.slotSeq > activeSlot.slotSeq,
        "slotSeq strictly increases for subsequent admitted slots")
    available(1)

    -- Moving far away and advancing time never reassigns or times out forgotten slot 1-1.
    raw[1][0], raw[1][1] = at(400, 400), at(12, 10)
    advance(2)
    advance(2)
    advance(1)
    assert(not services_ghostTrafficPool.ownsVehicle(1, 1))
    rx.ghostTrafficPromoteAck(context(1), gen(), 50, "1-1", activeSlot.lease, 10)
    assert(ghosts()[50].mode == "GHOST", "late ACK for forgotten slot is ignored")

    -- Forget on an idle (parked) slot drops availability and broadcasts forgotten=true with slotSeq.
    rx.ghostTrafficPoolForget(context(1), gen(), 2)
    assert(not services_ghostTrafficPool.ownsVehicle(1, 2))
    available(0)
    rem = last("ghostTrafficPoolRemove", -1)
    assert(rem and rem[4] == "1-2" and rem[5] == nil and rem[7] == true and rem[8] == secondReg.slotSeq)

    -- Forget on an unregistered (pending) slot immediately frees capacity and re-admit gets higher slotSeq.
    assert(spawnPool(1, 1))
    assert(services_ghostTrafficPool.ownsVehicle(1, 1))
    assert(not spawnPool(1, 2), "limit 1 blocks second spawn while pending slot exists")
    rx.ghostTrafficPoolForget(context(1), gen(), 1)
    local pendingForget = last("ghostTrafficPoolRemove", -1)
    assert(pendingForget and pendingForget[4] == "1-1" and pendingForget[7] == true
        and type(pendingForget[8]) == "number" and pendingForget[8] > secondReg.slotSeq,
        "forgetting pending slot includes strictly increasing slotSeq")
    assert(not services_ghostTrafficPool.ownsVehicle(1, 1))
    assert(spawnPool(1, 1), "reused vid=1 spawns immediately after forgetting pending slot")
    register(1, 1)
    local readmitState = last("ghostTrafficRealState", -1)[4]
    assert(readmitState and readmitState.slotSeq > pendingForget[8],
        "re-admitting reused vid=1 receives a strictly higher slotSeq")
    delete(1, 1)
end

-- Urgent promotion preempts a far REAL slot when the pool is exhausted.
do
    services_ghostTraffic.onPlayerDisconnect(3)
    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize = 3, 3
    services_ghostTraffic.settingsChanged()
    raw[1][0], raw[2][0] = at(0, 0), at(0, 500)
    ready(1)
    ready(2)
    assert(last("ghostTrafficPoolQuota", 1)[4] == 2 and last("ghostTrafficPoolQuota", 2)[4] == 1)
    assert(spawnPool(1, 1) and spawnPool(1, 2) and spawnPool(2, 1))
    register(1, 1); register(1, 2); register(2, 1)
    available(3)
    clock = clock + 100
    snapshot({ { 70, 200, 0, 0, 50, 0 }, { 71, 250, 0, 0, 50, 0 }, { 72, 300, 0, 0, 50, 0 },
        { 80, 60, 0, 0, 50, 0 }, { 81, 80, 0, 0, 50, 0 } }, clock)
    local leases = {}
    for _, id in ipairs({ 70, 71, 72 }) do
        rx.ghostTrafficPromote(context(1), gen(), id)
        leases[id] = last("ghostTrafficRealState", -1)[4]
    end
    assert(leases[70].serverVID == "1-1" and leases[71].serverVID == "1-2" and leases[72].serverVID == "2-1")
    available(0)
    -- 1-1 at 80 m (own), 1-2 at 90 m (own), 2-1 at 125 m from its player (farthest, foreign).
    raw[1][1], raw[1][2], raw[2][1] = at(80, 0), at(-90, 0), at(0, 375)

    rx.ghostTrafficPromote(context(1), gen(), 80, true)
    assert(ghosts()[80].mode == "GHOST", "slots still in PROMOTING are never preempted")
    for _, id in ipairs({ 70, 71, 72 }) do
        rx.ghostTrafficPromoteAck(context(leases[id].ownerPID), gen(), id, leases[id].serverVID,
            leases[id].lease, 10)
        assert(ghosts()[id].mode == "REAL")
    end
    rx.ghostTrafficPromote(context(1), gen(), 80, true)
    assert(ghosts()[80].mode == "GHOST", "a slot younger than 1 s is not preempted")
    advance(1)

    rx.ghostTrafficPromote(context(1), gen(), 80)
    rx.ghostTrafficPromote(context(1), gen(), 80, false)
    rx.ghostTrafficPromote(context(1), gen(), 80, 1)
    assert(ghosts()[80].mode == "GHOST", "without urgent == true an exhausted pool refuses promotion")

    raw[1][1], raw[1][2], raw[2][1] = at(14, 0), at(15, 0), at(0, 485)
    rx.ghostTrafficPromote(context(1), gen(), 80, true)
    assert(ghosts()[80].mode == "GHOST", "slots at or within 15 m of any player are not preempted")
    raw[1][1], raw[1][2], raw[2][1] = at(15, 0), at(-16, 0), at(0, 375)

    -- A stale known position at 85 m is not enough to preempt when the fresh MP read fails.
    raw[1][1], raw[1][2], raw[2][1] = nil, nil, nil
    local resumesBeforeStaleRead = count("ghostTrafficSimResume")
    local stateBeforeStaleRead = count("ghostTrafficRealState")
    rx.ghostTrafficPromote(context(1), gen(), 80, true)
    assert(ghosts()[80].mode == "GHOST" and count("ghostTrafficSimResume") == resumesBeforeStaleRead
        and count("ghostTrafficRealState") == stateBeforeStaleRead,
        "urgent promotion cannot preempt using a stale pose after MP position read fails")
    raw[1][1], raw[1][2], raw[2][1] = at(80, 0), at(-90, 0), at(0, 375)

    local resumes = count("ghostTrafficSimResume")
    rx.ghostTrafficPromote(context(1), gen(), 80, true)
    local urgentState = last("ghostTrafficRealState", -1)[4]
    assert(ghosts()[80].mode == "PROMOTING" and urgentState.ghostId == 80 and urgentState.active
        and urgentState.serverVID == "1-2" and urgentState.ownerPID == 1,
        "at age 1 s, urgent ghost can take its owner's slot just beyond 15 m")
    assert(ghosts()[71].mode == "GHOST" and ghosts()[70].mode == "REAL" and ghosts()[72].mode == "REAL")
    assert(count("ghostTrafficSimResume") == resumes + 1 and last("ghostTrafficSimResume")[4] == 71,
        "the preempted ghost returns to the host simulation")
    available(0)
    rx.ghostTrafficPromote(context(1), gen(), 71, true)
    assert(ghosts()[71].mode == "GHOST", "the preempted ghost keeps its cooldown")

    rx.ghostTrafficPromoteAck(context(1), gen(), 80, urgentState.serverVID, urgentState.lease, 10)
    assert(ghosts()[80].mode == "REAL")
    advance(2)
    raw[1][1], raw[1][2] = at(15, 0), at(6, 0)
    rx.ghostTrafficPromote(context(1), gen(), 81, true)
    local foreignState = last("ghostTrafficRealState", -1)[4]
    assert(ghosts()[81].mode == "PROMOTING" and ghosts()[72].mode == "GHOST"
        and foreignState.ghostId == 81 and foreignState.serverVID == "2-1" and foreignState.ownerPID == 2,
        "with no eligible own slot the farthest foreign slot is preempted")
end

do
    delete(1, 1); delete(1, 2); delete(2, 1)
    traffic.models = { "simple_traffic", "custom_fleet" }
    services_ghostTraffic.settingsChanged()
    ready(1); ready(2)
    local generation = gen()
    local catalog = {
        { model = "simple_traffic", config = "vivace_base" },
        { model = "custom_fleet", config = "compact" },
    }
    local host = last("ghostTrafficHostAssign")[1]
    rx.ghostTrafficCatalog(context(host), generation, catalog)
    local invalid = { vcf = { beamjoyGhostTrafficSpawn = "invalid" } }
    assert(services_ghostTrafficPool.denySpawn(context(1).sender, "outside_catalog", invalid))
    assert(not services_ghostTrafficPool.admitSpawn(context(1).sender, "outside_catalog", invalid, 10))
    assert(not spawnPool(1, 10, "outside_catalog") and not nativeSpawn(1, 10, "ordinary", "custom_fleet"))
    assert(spawnPool(1, 10) and spawnPool(1, 11) and spawnPool(2, 10, "custom_fleet", 2))
    assert(context(2).sender.vehicles[10].isAi, "arbitrary catalog models are AI even without traffic in the key")
    register(1, 10); register(1, 11)
    local parkedBefore = count("ghostTrafficRealState")
    register(2, 10, generation, 1)
    assert(count("ghostTrafficRealState") == parkedBefore, "registration cannot swap the admitted model")
    register(2, 10, generation, 2)
    available(3)
    clock = clock + 100
    snapshot({ { 111, 200, 0, 90, 50, 2 }, { 112, 250, 0, 90, 50, 2 },
        { 113, 300, 0, 90, 50, 1 }, { 114, 50, 0, 90, 50, 2 },
        { 115, 70, 0, 90, 50, 2 }, { 116, 1000, 0, 90, 50, 1 }, { 117, 60, 0, 90, 50, 2 } }, clock)
    local leases = {}
    local function promoteAndAck(id, urgent)
        rx.ghostTrafficPromote(context(1), generation, id, urgent)
        leases[id] = last("ghostTrafficRealState", -1)[4]
        assert(leases[id].active and leases[id].ghostId == id and ghosts()[id].mode == "PROMOTING")
        rx.ghostTrafficPromoteAck(context(leases[id].ownerPID), generation, id, leases[id].serverVID, leases[id].lease, 10)
    end
    promoteAndAck(111)
    assert(leases[111].serverVID == "2-10", "ordinary promotion takes a matching remote config")
    local refreshFoci, refreshes = services_ghostTraffic.refreshFoci, 0
    services_ghostTraffic.refreshFoci = function()
        refreshes = refreshes + 1
        refreshFoci()
    end
    rx.ghostTrafficPromote(context(1), generation - 1, 112, true)
    rx.ghostTrafficPromote(context(1), generation, 999, true)
    rx.ghostTrafficPromote(context(1), generation, 111, true)
    assert(refreshes == 0, "stale, missing and occupied ghosts do not refresh player foci")
    rx.ghostTrafficPromote(context(1), generation, 112)
    assert(ghosts()[112].mode == "GHOST", "ordinary promotion refuses an idle slot of a different model")

    advance(1)
    raw[2][10] = at(0, 484)
    promoteAndAck(114, true)
    assert(leases[114].serverVID == "2-10" and leases[114].pose[6] == 2,
        "urgent promotion preempts a matching victim before using a different idle model")
    local resume = last("ghostTrafficSimResume")
    assert(resume[4] == 111 and resume[9] == 2, "urgent promotion uses a safe match and preserves the victim config")

    promoteAndAck(112, true)
    assert(leases[112].serverVID == "1-10" and leases[112].pose[6] == 1 and ghosts()[112].pose[6] == 2,
        "urgent fallback uses the idle slot's config in the outgoing pose without mutating the snapshot row")
    promoteAndAck(113)
    raw[1][10], raw[1][11], raw[2][10] = at(16, 0), at(-14, 0), at(0, 485)
    advance(1)
    local getPositionRaw, matchingReads = MP.GetPositionRaw, 0
    MP.GetPositionRaw = function(pid, vid)
        if pid == 2 and vid == 10 then matchingReads = matchingReads + 1 end
        return getPositionRaw(pid, vid)
    end
    promoteAndAck(115, true)
    MP.GetPositionRaw = getPositionRaw
    assert(matchingReads == 1, "unsafe matching victim is read only once before falling back")
    assert(leases[115].serverVID == "1-10" and leases[115].pose[6] == 1)
    resume = last("ghostTrafficSimResume")
    assert(resume[4] == 112 and resume[9] == 1 and ghosts()[112].pose[6] == 1,
        "preempting a fallback resumes its ghost with the real slot's config")

    raw[1][10] = at(250, 0)
    rx.ghostTrafficDemote(context(1), generation, 115)
    assert(ghosts()[115].mode == "GHOST" and ghosts()[115].pose[6] == 1)
    refreshes = 0
    rx.ghostTrafficPromote(context(1), generation, 112, true)
    assert(ghosts()[112].mode == "GHOST" and refreshes == 0, "urgent cooldown blocks re-promotion before refreshing foci")
    services_ghostTraffic.refreshFoci = refreshFoci
    advance(1)
    rx.ghostTrafficPromote(context(1), generation, 112, true)
    assert(ghosts()[112].mode == "GHOST", "urgent cooldown still applies after 1 s")
    advance(1)
    rx.ghostTrafficPromote(context(1), generation, 112)
    assert(ghosts()[112].mode == "GHOST", "ordinary cooldown still applies after 2 s")
    promoteAndAck(112, true)

    raw[1][10] = at(250, 0)
    rx.ghostTrafficDemote(context(1), generation, 112)
    rx.ghostTrafficPromote(context(1), generation, 116)
    assert(ghosts()[116].mode == "GHOST", "ordinary promotion keeps its 95 m limit")
    promoteAndAck(116, true)
    assert(leases[116].pose[6] == 1, "urgent promotion allows 15 m for snapshot lag")

    traffic.ghostRealPoolSize = 4
    services_ghostTraffic.settingsChanged()
    assert(gen() == generation and spawnPool(2, 11, "custom_fleet", 2))
    register(2, 11, generation, 2)
    available(0)
    rx.ghostTrafficPromote(context(1), generation, 117)
    rx.ghostTrafficPromote(context(1), generation, 117, true)
    assert(ghosts()[117].mode == "GHOST", "at the active cap even urgent requests wait without a safe victim")
    raw[1][10], raw[1][11], raw[2][10] = at(75, 0), at(-85, 0), at(0, 468)
    advance(1)
    promoteAndAck(117, true)
    assert(leases[117].serverVID == "2-10" and leases[117].pose[6] == 2 and ghosts()[114].mode == "GHOST",
        "at the active cap urgent uses a matching safe victim despite another matching car being parked")
    available(0)
end

do
    delete(1, 10); delete(1, 11); delete(2, 10); delete(2, 11)
    services_ghostTraffic.onMapChanged()
    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize = 4, 4
    services_ghostTraffic.settingsChanged()
    ready(1)
    local generation = gen()
    for vid = 1, 4 do
        assert(spawnPool(1, vid))
        register(1, vid)
    end

    local quotas = count("ghostTrafficPoolQuota")
    local removals = count("ghostTrafficPoolRemove")
    ready(2)
    assert(count("ghostTrafficPoolQuota") == quotas + 1, "joining only sends a quota to the new player")
    assert(last("ghostTrafficPoolQuota", 1)[4] == 4 and last("ghostTrafficPoolQuota", 2)[4] == 0)
    available(4, 2)
    assert(count("ghostTrafficPoolRemove") == removals)
    for vid = 1, 4 do assert(services_ghostTrafficPool.ownsVehicle(1, vid)) end
    assert(not spawnPool(2, 1))
    local quotaMessage = last("ghostTrafficPoolQuota", 2)
    local denied = last("ghostTrafficPoolDenied", 2)
    assert(count("ghostTrafficPoolQuota") == quotas + 2 and quotaMessage[3] == generation and quotaMessage[4] == 0)
    assert(denied and denied[3] == generation, "denied spawn resyncs quota and notifies the requester")

    raw[1][0] = at(0, 0)
    clock = clock + 100
    snapshot({ { 121, 200, 0, 0, 50, 1 }, { 122, 300, 0, 0, 50, 1 }, { 123, 50, 0, 0, 50, 1 } }, clock)
    local busy = {}
    for _, id in ipairs({ 121, 122 }) do
        rx.ghostTrafficPromote(context(1), generation, id)
        local state = last("ghostTrafficRealState", -1)[4]
        assert(state.active and state.ghostId == id)
        local vid = tonumber(state.serverVID:match("%-(%d+)$"))
        raw[1][vid] = at(state.pose[2] / 10, state.pose[3] / 10)
        rx.ghostTrafficPromoteAck(context(1), generation, id, state.serverVID, state.lease, 10)
        busy[vid] = true
    end
    local quotaUpdates = count("ghostTrafficPoolQuota")
    traffic.ghostMaxRealVehicles = 1
    services_ghostTraffic.settingsChanged()
    available(0)
    assert(count("ghostTrafficPoolQuota") == quotaUpdates, "changing only the active cap leaves spawn quotas intact")
    assert(gen() == generation and count("ghostTrafficPoolRemove") == removals)
    rx.ghostTrafficPromote(context(1), generation, 123)
    assert(ghosts()[123].mode == "GHOST", "lowering the active cap blocks ordinary promotion despite idle cars")
    for _, id in ipairs({ 121, 122 }) do assert(ghosts()[id].mode == "REAL") end

    traffic.ghostMaxRealVehicles = 3
    services_ghostTraffic.settingsChanged()
    available(1)
    assert(count("ghostTrafficPoolQuota") == quotaUpdates)

    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize = 2, 2
    services_ghostTraffic.settingsChanged()
    available(0)
    assert(gen() == generation and last("ghostTrafficPoolQuota", 1)[4] == 2)
    assert(last("ghostTrafficPoolQuota", 2)[4] == 0 and not spawnPool(2, 1))
    for vid = 1, 4 do
        if not busy[vid] then delete(1, vid) end
    end
    assert(count("ghostTrafficPoolRemove") == removals + 2)
    for vid in pairs(busy) do assert(services_ghostTrafficPool.ownsVehicle(1, vid)) end
    for _, id in ipairs({ 121, 122 }) do assert(ghosts()[id].mode == "REAL") end

    services_ghostTraffic.onPlayerDisconnect(2)
    traffic.ghostRealPoolSize = 4
    services_ghostTraffic.settingsChanged()
    ready(2)
    assert(last("ghostTrafficPoolQuota", 1)[4] == 2 and last("ghostTrafficPoolQuota", 2)[4] == 2)
    assert(spawnPool(2, 1) and spawnPool(2, 2) and not spawnPool(2, 3))
end
do
    for pid = 1, 2 do
        for vid = 1, 4 do
            if services_ghostTrafficPool.ownsVehicle(pid, vid) then delete(pid, vid) end
        end
    end
    services_ghostTraffic.onMapChanged()
    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize, traffic.ghostRealPerPlayer = 2, 5, 3
    traffic.ghostPromoteDist = 60
    services_ghostTraffic.settingsChanged()
    ready(1)
    local generation = gen()
    assert(last("ghostTrafficPoolQuota", 1)[4] == 5, "a sole focused owner fills the sleeping pool reserve up to poolLimit")
    for vid = 1, 5 do
        assert(spawnPool(1, vid))
        register(1, vid)
    end
    assert(not spawnPool(1, 6))

    raw[1][0] = at(0, 0)
    clock = clock + 100
    snapshot({ { 201, 700, 0, 90, 50, 1 } }, clock)
    rx.ghostTrafficPromote(context(1), generation, 201)
    assert(ghosts()[201].mode == "GHOST", "normal promotion now stops at 60 m")
    rx.ghostTrafficPromote(context(1), generation, 201, true)
    assert(ghosts()[201].mode == "PROMOTING", "urgent promotion extends the updated radius by 15 m")
    local lease = last("ghostTrafficRealState", -1)[4]
    rx.ghostTrafficPromoteAck(context(1), generation, 201, lease.serverVID, lease.lease, 10)
    local busyVID = tonumber(lease.serverVID:match("%-(%d+)$"))
    raw[1][busyVID] = at(84, 0)
    services_ghostTrafficPool.slowUpdate({ [1] = { 0, 0 } })
    assert(ghosts()[201].mode == "REAL")

    traffic.ghostMaxGhosts, traffic.ghostRealPerPlayer = 0, 1
    services_ghostTraffic.settingsChanged()
    assert(gen() == generation and last("ghostTrafficPoolQuota", 1)[4] == 5,
        "changing per-player active limit does not shrink the sleeping reserve quota")
    snapshot({}, clock + 1)
    assert(ghosts()[201].mode == "REAL", "the lease survives even when the new ghost budget is zero")
    for vid = 1, 5 do if vid ~= busyVID then delete(1, vid) end end
    assert(services_ghostTrafficPool.ownsVehicle(1, busyVID))
    available(0)
    raw[1][busyVID] = at(86, 0)
    services_ghostTrafficPool.slowUpdate({ [1] = { 0, 0 } })
    assert(ghosts()[201].mode == "GHOST", "85 m is the updated demotion threshold")
    snapshot({}, clock + 2)
    assert(not ghosts()[201], "the next frame can remove the released ghost")
    delete(1, busyVID)
end
do
    services_ghostTraffic.onMapChanged()
    traffic.ghostMaxGhosts = 2
    services_ghostTraffic.settingsChanged()
    ready(1)
    ready(2)
    local generation = gen()
    assert(spawnPool(1, 1))
    register(1, 1)
    raw[1][0], raw[1][1] = at(0, 0), at(15, 0)
    local real, near, far = { 1, 150, 0, 90, 50, 1 }, { 2, 2000, 0, 90, 50, 1 }, { 3, 3000, 0, 90, 50, 1 }
    snapshot({ real, near }, 1)
    rx.ghostTrafficPromote(context(1), generation, 1)
    local lease = last("ghostTrafficRealState", -1)[4]
    rx.ghostTrafficPromoteAck(context(1), generation, 1, lease.serverVID, lease.lease, 10)
    assert(ghosts()[1].mode == "REAL")
    local pauses = count("ghostTrafficSimPause")
    assert(last("ghostTrafficSimPause")[5][1] == 1 and last("ghostTrafficSimPause")[5][2] == real[2])

    package.path = "BeamJoyClient/lua/?.lua;" .. package.path
    local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
    local sim = require("ge/extensions/beamjoy/ghostTrafficSim")
    map = { getMap = function() return { nodes = {
        a = { pos = { x = -600, y = 0, z = 0 }, radius = 4, links = { b = { inNode = "a" } } },
        b = { pos = { x = 600, y = 0, z = 0 }, radius = 4, links = {} },
    } } end }
    assert(roads.build())
    sim.setFoci({ { 1, 0, 0 } })
    sim.restore({ near, far })
    assert(#sim.snapshot() == 2 and sim.pose(2) and sim.pose(3) and not sim.pose(1))

    snapshot(sim.snapshot(), 2)
    assert(count("ghostTrafficSimPause") == pauses, "the original pause starts the retry interval")
    clock = clock + 1
    snapshot(sim.snapshot(), 3)
    local retry = last("ghostTrafficSimPause")
    assert(count("ghostTrafficSimPause") == pauses + 1 and retry[1] == 1 and retry[3] == generation
        and retry[4] == 1 and retry[5][1] == 1, "only the missing REAL ID is retried on the host")
    snapshot(sim.snapshot(), 4)
    assert(count("ghostTrafficSimPause") == pauses + 1 and ghosts()[1].mode == "REAL"
        and not ghosts()[3], "rejected frames preserve the lease and cannot trigger a burst of retries")

    sim.pause(retry[4], retry[5])
    sim.fill(2)
    local repaired = sim.snapshot()
    assert(#repaired == 2 and sim.pose(2) and not sim.pose(3))
    snapshot(repaired, 4)
    assert(ghosts()[1].mode == "REAL" and ghosts()[1].pose[2] == real[2] and ghosts()[2] and not ghosts()[3]
        and count("ghostTrafficSimPause") == pauses + 1, "the repaired frame fits the budget and keeps REAL")
    clock = clock + 9
    services_ghostTraffic.onSlowUpdate()
    assert(gen() == generation, "the repaired frame prevents host migration")
end
do
    delete(1, 1)
    services_ghostTraffic.onMapChanged()
    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize, traffic.ghostRealPerPlayer = 2, 2, 2
    services_ghostTraffic.settingsChanged()
    ready(4, true)
    assert(last("ghostTrafficPoolQuota", 4)[4] == 0 and not spawnPool(4, 1),
        "a ready observer without a focus cannot reserve or spawn pool slots")
    raw[2][0] = at(12, 10)
    ready(2)
    assert(last("ghostTrafficPoolQuota", 2)[4] == 2, "the focused player gets the unused quota")
    for vid = 1, 2 do
        assert(spawnPool(2, vid))
        register(2, vid)
    end
    available(2)

    local row = { 301, 150, 100, 90, 50, 1 }
    snapshot({ row }, 1)
    rx.ghostTrafficPromote(context(2), gen(), row[1])
    local state = last("ghostTrafficRealState", -1)[4]
    local busyVID = tonumber(state.serverVID:match("%-(%d+)$"))
    raw[2][busyVID] = at(15, 10)
    rx.ghostTrafficPromoteAck(context(2), gen(), row[1], state.serverVID, state.lease, 10)
    available(1)

    raw[2][0], raw[4][0] = nil, at(14, 10)
    local realStates = count("ghostTrafficRealState")
    advance(5)
    available(1)
    assert(last("ghostTrafficPoolQuota", 2)[4] == 2, "the focus grace period preserves the existing quota")
    clock = clock + 6
    snapshot({ row }, clock)
    services_ghostTraffic.refreshFoci()
    traffic.ghostMaxRealVehicles = 3
    services_ghostTraffic.settingsChanged()
    available(0) -- Publishing with the previous quota must already exclude the unfocused idle slot.

    services_ghostTraffic.onSlowUpdate()
    assert(last("ghostTrafficPoolQuota", 2)[4] == 0 and last("ghostTrafficPoolQuota", 4)[4] == 0,
        "an unfocused owner loses spawn quota but their cars still count until deleted")
    delete(2, 3 - busyVID)
    assert(last("ghostTrafficPoolQuota", 4)[4] == 1 and spawnPool(4, 1))
    assert(not spawnPool(4, 2), "the busy slot still occupies one physical place")
    assert(ghosts()[row[1]].mode == "REAL" and services_ghostTrafficPool.ownsVehicle(2, busyVID)
        and count("ghostTrafficRealState") == realStates, "losing focus preserves the busy slot and its lease")

    raw[2][0] = at(12, 10)
    advance(1)
    assert(last("ghostTrafficPoolQuota", 2)[4] == 1 and ghosts()[row[1]].mode == "REAL",
        "returning focus restores quota for the existing busy slot")
    delete(2, busyVID)
    delete(4, 1)
end
do
    -- Issue #233: sleeping pool reserve can grow past ghostRealPerPlayer up to ghostRealPoolSize
    -- while ghostRealPerPlayer caps only active promoted vehicles near each player.
    services_ghostTraffic.onMapChanged()
    traffic.ghostMaxGhosts = 100
    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize, traffic.ghostRealPerPlayer = 10, 24, 10
    traffic.ghostPromoteDist = 95
    services_ghostTraffic.settingsChanged()
    raw[4][0] = nil
    ready(4, true)
    raw[1][0] = at(0, 0)
    ready(1)
    local generation = gen()
    assert(last("ghostTrafficPoolQuota", 4)[4] == 0 and not spawnPool(4, 1),
        "observer without focus still gets zero reserve quota")
    assert(last("ghostTrafficPoolQuota", 1)[4] == 24,
        "a single focused player gets the full 24-slot sleeping reserve quota")
    for vid = 1, 24 do
        assert(spawnPool(1, vid))
        register(1, vid)
    end
    assert(not spawnPool(1, 25))

    local rows = {}
    for i = 1, 12 do
        rows[i] = { 400 + i, 100 + i * 10, 0, 90, 50, 1 }
    end
    clock = clock + 100
    snapshot(rows, clock)
    for i = 1, 10 do
        rx.ghostTrafficPromote(context(1), generation, 400 + i)
        assert(ghosts()[400 + i].mode == "PROMOTING")
    end
    rx.ghostTrafficPromote(context(1), generation, 411)
    assert(ghosts()[411].mode == "GHOST", "11th active promotion is blocked by maxReal/perPlayer = 10")

    -- Test perPlayer < activeLimit: player 1 cannot exceed perPlayer even when global activeLimit allows more.
    for vid = 1, 24 do delete(1, vid) end
    services_ghostTraffic.onMapChanged()
    traffic.ghostMaxRealVehicles, traffic.ghostRealPoolSize, traffic.ghostRealPerPlayer = 4, 12, 2
    services_ghostTraffic.settingsChanged()
    raw[1][0] = at(0, 0)
    raw[2][0] = nil
    ready(1)
    generation = gen()
    assert(last("ghostTrafficPoolQuota", 1)[4] == 12)
    for vid = 1, 12 do
        assert(spawnPool(1, vid))
        register(1, vid)
    end
    clock = clock + 100
    local fourRows = {
        { 501, 100, 0, 90, 50, 1 },
        { 502, 120, 0, 90, 50, 1 },
        { 503, 140, 0, 90, 50, 1 },
        { 504, 160, 0, 90, 50, 1 },
    }
    snapshot(fourRows, clock)
    rx.ghostTrafficPromote(context(1), generation, 501)
    rx.ghostTrafficPromote(context(1), generation, 502)
    assert(ghosts()[501].mode == "PROMOTING" and ghosts()[502].mode == "PROMOTING")
    rx.ghostTrafficPromote(context(1), generation, 503)
    assert(ghosts()[503].mode == "GHOST", "player 1 is capped at ghostRealPerPlayer = 2 active cars")

    -- Player 2 can borrow player 1's idle reserve slots up to their own perPlayerLimit (and global activeLimit = 4).
    raw[2][0] = at(10, 0)
    ready(2)
    rx.ghostTrafficPromote(context(2), generation, 503)
    rx.ghostTrafficPromote(context(2), generation, 504)
    assert(ghosts()[503].mode == "PROMOTING" and ghosts()[504].mode == "PROMOTING")

    -- Pool size validation bounds: 100 accepted, 101 rejected.
    assert(services_ghostTraffic.validateSettings({ ghostRealPoolSize = 100 }).ghostRealPoolSize == 100)
    assert(services_ghostTraffic.validateSettings({ ghostRealPoolSize = 101 }) == nil)
end
print("ghost traffic pool server regression PASS")
