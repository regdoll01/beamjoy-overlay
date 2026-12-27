-- SPDX-License-Identifier: GPL-3.0-only
local clock, messages, packets, callbacks, registered = 10, {}, {}, {}, {}
local function encode(value)
    if type(value) == "number" then return tostring(value) end
    if type(value) == "string" then return '"' .. value .. '"' end
    local children = {}
    for i, child in ipairs(value) do children[i] = encode(child) end
    return "[" .. table.concat(children, ",") .. "]"
end
local inputs = {}
utils_json = { stringifyRaw = encode, parse = function(input) return inputs[input] end }
MP = {
    RegisterEvent = function(event, callback) registered[event] = callback end,
    CreateTimer = function() return { GetCurrent = function() return clock end } end,
    GetPositionRaw = function(pid)
        return { pos = { pid == 2 and 900000 or -900000, -900000, 0 } }, ""
    end,
    TriggerClientEvent = function(pid, event, data)
        assert(event == "BJGhostTrafficSnap" and #data < 3800)
        packets[#packets + 1] = { pid, data }
    end,
}
communications_tx = {
    ALL_PLAYERS = -1,
    sendToPlayer = function(pid, event, ...) messages[#messages + 1] = { pid, event, ... } end,
}
communications_rx = { addHandler = function(name, callback) callbacks[name] = callback end }
GetCurrentTime = function() return clock end
services_config = { data = { Traffic = { enabled = true } } }
local players = {
    [1] = { playerID = 1, vehicles = { [0] = {} } },
    [2] = { playerID = 2, vehicles = { [0] = {} } },
    [3] = { playerID = 3, vehicles = { [0] = {} } },
}
services_players = { players = players }
services_ghostTrafficPool = dofile("BeamJoyServer/services/ghostTrafficPool.lua")
local svc = dofile("BeamJoyServer/services/ghostTraffic.lua")
services_ghostTraffic = svc
services_ghostTrafficPool.onInit()
svc.onInit()
local rx = _G[registered.BJGhostTrafficSnap]
local function connect(pid)
    callbacks.clientConnection({ senderID = pid, sender = players[pid] })
end
local function lastAssignment()
    for i = #messages, 1, -1 do
        if messages[i][2] == "ghostTrafficHostAssign" then return messages[i][1], messages[i][3] end
    end
end
local function send(pid, gen, seq, part, count, rows)
    local payload = { gen, seq, part, count, rows }
    local data = encode(payload)
    inputs[data] = payload
    rx(pid, data)
end

assert(svc.getConfig().backend == "native" and not svc.isActive())
assert(svc.getConfig().ghostMaxGhosts == 120 and svc.getConfig().ghostMaxRealVehicles == 10)
assert(svc.validateSettings({ backend = "ghost", ghostMaxGhosts = 0, ghostMaxRealVehicles = 1 }))
assert(svc.validateSettings({ ghostMaxGhosts = 300, ghostMaxRealVehicles = 25 }))
for _, invalid in ipairs({ { backend = "other" }, { ghostMaxGhosts = 301 }, { ghostMaxGhosts = -1 },
    { ghostMaxGhosts = 5.5 }, { ghostMaxRealVehicles = 0 }, { ghostMaxRealVehicles = 26 },
    { ghostMaxRealVehicles = "25" } }) do
    assert(svc.validateSettings(invalid) == nil)
end

local grids = { "football", "escort", "avalanche", "race", "hunter", "infected", "derby" }
for _, name in ipairs(grids) do
    local key = "services_" .. name .. "Grid"
    _G[key] = { sessions = { { state = "LOBBY" } } }
    local config, errorKey = svc.validateSettings({ backend = "ghost" })
    assert(not config and errorKey == "beamjoy.ghostTraffic.modeActive", name)
    _G[key] = nil
end
services_avalancheGrid = { hasSessions = function() return true end }
assert(not svc.validateSettings({ backend = "ghost" }))
services_avalancheGrid = nil

svc.onSlowUpdate()
connect(2)
connect(1)
connect(3)
local conf = services_config.data.Traffic
conf.backend, conf.ghostMaxGhosts = "ghost", 150
svc.settingsChanged()
local pid, assignment = lastAssignment()
assert(pid == 2 and #assignment.foci == 3)
local gen = assignment.generation
local ctx = { senderID = pid, sender = players[pid] }
for _, name in ipairs(grids) do
    for _, action in ipairs({ "Start", "StartNow", "Join" }) do
        assert(svc.rejectModeEvent(name .. action, ctx), name .. action)
    end
    assert(svc.rejectModeCommand(name, ctx), name)
end
assert(svc.rejectModeEvent("raceFreeroamStart", ctx))
assert(svc.rejectModeEvent("busRunStarted", ctx))
assert(svc.rejectModeEvent("deliveryStart", ctx))
assert(not svc.rejectModeEvent("raceLeave", ctx))

packets = {}
for part = 3, 1, -1 do
    local chunk = {}
    for i = 1, 50 do
        local id = (part - 1) * 50 + i
        chunk[i] = { id, 9000000 + i, -9000000, 359, 160, 0 }
    end
    send(2, gen, 1, part, 3, chunk)
    if part > 1 then assert(not next(svc.getSnapshot())) end
end
assert(svc.getSnapshot()[150].mode == "GHOST")
assert(svc.setGhostMode(150, "PROMOTING") and svc.getSnapshot()[150].mode == "PROMOTING")
assert(not svc.setGhostMode(150, "invalid"))
local localParts, distantParts = 0, 0
for _, packet in ipairs(packets) do
    if packet[1] == 2 then
        assert(#packet[2] > 1000)
        localParts = localParts + 1
    else
        assert(packet[2]:match("%[%]%]$"))
        distantParts = distantParts + 1
    end
end
assert(localParts == 3 and distantParts == 2)

svc.onPlayerDisconnect(2)
pid, assignment = lastAssignment()
assert(pid == 1 and #assignment.lastSnapshot == 150 and #assignment.foci == 2)
assert(assignment.generation > gen)
send(2, gen, 2, 1, 1, {})
send(1, gen, 2, 1, 1, {})
assert(svc.getSnapshot()[150])

clock = clock + 4
svc.onSlowUpdate()
local nextPID, nextAssignment = lastAssignment()
assert(nextPID == 3 and nextAssignment.generation > assignment.generation)
send(3, nextAssignment.generation, 1, 1, 1, {})
assert(not next(svc.getSnapshot()))

svc.onMapChanged()
assert(not next(svc.getSnapshot()) and svc.isActive())
connect(1)
pid, assignment = lastAssignment()
assert(pid == 1 and #assignment.lastSnapshot == 0)
send(1, assignment.generation, 1, 1, 1, { { 1, -9000000, -9000000, 0, 0, 0 } })
assert(svc.getSnapshot()[1])
-- Rows are copied to a dense numeric array before relay, dropping hostile object keys.
send(1, assignment.generation, 2, 1, 1, { { 2, 10, 20, 90, 50, 0, extra = "bad" } })
assert(svc.getSnapshot()[2] and svc.getSnapshot()[2].pose.extra == nil)
assert(#svc.getSnapshot()[2].pose == 6 and svc.getSnapshot()[2].pose[6] == 0)
-- A malformed newer frame must not discard the partially received valid frame.
send(1, assignment.generation, 3, 1, 2, { { 3, 10, 20, 90, 50, 0 } })
send(1, assignment.generation, 4, 1, 1, { { 4, "bad", 20, 90, 50, 0 } })
send(1, assignment.generation, 3, 2, 2, { { 4, 30, 40, 90, 50, 0 } })
assert(svc.getSnapshot()[3] and svc.getSnapshot()[4], "valid incoming frame survives malformed newer seq")
-- Transient GetPositionRaw failure preserves last known focus instead of cutting player stream to zero.
local originalGetPos = MP.GetPositionRaw
players[1].vehicles = { ["0"] = {} }
MP.GetPositionRaw = function(pid)
    if pid == 1 then return nil, "unavailable" end
    return originalGetPos(pid)
end
svc.onSlowUpdate()
packets = {}
send(1, assignment.generation, 5, 1, 1, { { 5, -9000000, -9000000, 0, 0, 0 } })
local preserved = false
for _, packet in ipairs(packets) do
    if packet[1] == 1 and not packet[2]:match("%[%]%]$") then preserved = true end
end
assert(preserved, "transient GetPositionRaw failure keeps last known focus and AOI stream")
-- Removing the player's last non-AI vehicle (empty or AI-only) clears lastFoci immediately.
MP.GetPositionRaw = originalGetPos
players[1].vehicles = {}
packets = {}
svc.onSlowUpdate()
local clearedFoci = false
for _, packet in ipairs(packets) do
    if packet[1] == 1 and packet[2]:match('"foci"') and packet[2]:match("%[%]%]$") then clearedFoci = true end
end
assert(clearedFoci, "deleting last ordinary vehicle clears focus and lastFoci")
players[1].vehicles = { [1] = { isAi = true } }
packets = {}
svc.onSlowUpdate()
local aiOnlyCleared = false
for _, packet in ipairs(packets) do
    if packet[1] == 1 and packet[2]:match('"foci"') and packet[2]:match("%[%]%]$") then aiOnlyCleared = true end
end
assert(aiOnlyCleared, "AI-only vehicle list does not preserve stale player focus")
players[1].vehicles = { [0] = {} }
svc.onPlayerDisconnect(1)
assert(not next(svc.getSnapshot()))
conf.backend = "native"
svc.settingsChanged()
assert(not svc.isActive() and not svc.rejectModeEvent("raceStart", ctx))
print("ghost traffic server regression PASS")
