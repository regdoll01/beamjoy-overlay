-- SPDX-License-Identifier: GPL-3.0-only
package.path = "BeamJoyClient/lua/?.lua;" .. package.path
local base = "ge/extensions/beamjoy/ghostTraffic"
local roads, sim, render = require(base .. "Roads"), require(base .. "Sim"), require(base .. "Render")
local rx, tx, objects, records, ids, trace = {}, {}, {}, {}, {}, {}
local spawns, marks, ghostHides, ghostShows, inserted, removed = 0, 0, 0, 0, 0, 0
local player, camera
local placementDirection
RESET_PHYSICS = 7

vec3 = function(x, y, z) return { x = x, y = y, z = z } end
quat = function(x, y, z, w) return { x = x, y = y, z = z, w = w } end
quatFromDir = function(direction)
    placementDirection = direction
    return quat(0, 0, 0, 1)
end
getCameraPosition = function() return camera or player end
castRayStatic = function() return 3 end
local nodes = {
    a = { pos = vec3(-100, 20, 10), radius = 4, links = { b = { inNode = "a" } } },
    b = { pos = vec3(600, 20, 10), radius = 4, links = {} },
}
map = { getMap = function() return { nodes = nodes } end, request = function() end }
local sceneVehicles = {}
be = {
    getObjectByID = function(_, id) return objects[id] end,
    getPlayerVehicle = function()
        return player and { getID = function() return 1000 end, getPosition = function() return player end }
    end,
    getObjectCount = function()
        sceneVehicles = {}
        for _, veh in pairs(objects) do sceneVehicles[#sceneVehicles + 1] = veh end
        if player then
            sceneVehicles[#sceneVehicles + 1] = {
                getActive = function() return true end,
                getID = function() return -1 end,
                getPosition = function() return player end,
                getDirectionVector = function() return vec3(1, 0, 0) end,
                getVelocity = function() return { x = 0, y = 0, z = 0, length = function() return 0 end } end,
            }
        end
        return #sceneVehicles
    end,
    getObject = function(_, index) return sceneVehicles[index + 1] end,
}

local function makeVehicle(id, pos)
    local v = {
        pos = pos, id = id, _active = true, alpha = 1, speed = vec3(13.3, 0, 0),
        getID = function(self) return self.id end,
        getActive = function(self) return self._active end,
        getPosition = function(self) return self.pos end,
        getDirectionVector = function() return vec3(1, 0, 0) end,
        getVelocity = function(self) return { x = self.speed.x, y = self.speed.y, z = self.speed.z, length = function() return math.abs(self.speed.x) end } end,
        setPositionRotation = function(self, x, y, z)
            self.pos = vec3(x, y, z)
            trace[#trace + 1] = "teleport"
        end,
        requestReset = function(self, mode)
            assert(mode == RESET_PHYSICS)
            self.speed = vec3(0, 0, 0)
            trace[#trace + 1] = "reset"
        end,
        setActive = function(self, value)
            self._active = value == 1 or value == true
            trace[#trace + 1] = self._active and "activate" or "deactivate"
        end,
        setMeshAlpha = function(self, value)
            self.alpha = value
            trace[#trace + 1] = value == 0 and "hide" or "show"
        end,
        getRefNodeId = function() return 0 end,
        applyClusterVelocityScaleAdd = function(self, _, _, x, y, z)
            self.speed = vec3(x, y, z)
            trace[#trace + 1] = "impulse"
        end,
        queueLuaCommand = function(self, cmd)
            if cmd:find("ai.", 1, true) then self.ai = cmd end
        end,
        delete = function(self) objects[self.id] = nil; self.deleted = true end,
    }
    objects[id] = v
    return v
end

local drivers = {}
extensions = {
    MPVehicleGE = {
        getVehicleByGameID = function(id)
            if id == 1000 and player then return { isLocal = true } end
            return records[ids[id]]
        end,
        getVehicles = function() return records end,
        getVehicleByServerID = function(serverVID) return records[serverVID] end,
    },
    gameplay_traffic = {
        getTrafficData = function() return drivers end,
        insertTraffic = function(id, ignoreAi, ignoreVehiclePool)
            assert(not ignoreAi and ignoreVehiclePool)
            drivers[id] = {}
            inserted = inserted + 1
        end,
        removeTraffic = function(id) drivers[id] = nil; removed = removed + 1 end,
    },
}
local function publishVehicle(id, serverVID)
    ids[id] = serverVID
    records[serverVID] = { gameVehicleID = id, isSpawned = true, serverVehicleString = serverVID,
        serverVehicleID = tonumber(serverVID:match("%-(%d+)$")) }
end
jsonReadFile = function(path)
    assert(path == "/vehicles/simple_traffic/vivace_base.pc")
    return { licenseName = "PRESET", parts = {
        traffic_licenseplate_F = "traffic_licenseplate_F_US",
        traffic_licenseplate_R = "traffic_licenseplate_R_US",
        licenseplate_design_2_1 = "stock_plate",
    } }
end
spawn = { spawnVehicle = function(model, config, pos, _, options)
    assert(model == "simple_traffic" and type(config.beamjoyGhostTrafficSpawn) == "string")
    assert(config.parts.traffic_licenseplate_F == "" and config.parts.traffic_licenseplate_R == "traffic_licenseplate_R_EU")
    assert(config.parts.licenseplate_design_2_1 == "mod_plate")
    assert(config.licenseName == nil and options.licenseText == nil)
    assert(options.autoEnterVehicle == false and pos.z == (player or camera).z - 500)
    spawns = spawns + 1
    return makeVehicle(spawns, pos)
end }
beamjoy_vehicles = { vehicles = {}, forcedAiVids = {}, markVehicleAsAi = function(id)
    marks = marks + 1
    assert(objects[id])
    beamjoy_vehicles.forcedAiVids[id] = true
end }
AddPreloadedDependencies = function() end
Table = function() return {} end
beamjoy_traffic = require("ge/extensions/beamjoy/traffic")
beamjoy_traffic.data.backend = "ghost"
beamjoy_traffic.data.plateShape, beamjoy_traffic.data.plateFrontUsage, beamjoy_traffic.data.plateDesign = "eu", "none", "mod_plate"
beamjoy_traffic.isNativeIdle = function() return true end
local deferPermit
beamjoy_communications = {
    addHandler = function(event, callback) rx[event] = callback; return event end,
    removeHandler = function(event) rx[event] = nil end,
    send = function(event, ...)
        tx[#tx + 1] = { event, ... }
        if event == "ghostTrafficPoolRequestSpawn" and not deferPermit then
            local gen, requestId = ...
            beamjoy_ghostTrafficPool.handlers().ghostTrafficPoolSpawnPermit(gen, requestId, "permit:" .. requestId)
        end
    end,
}
local function assertPaint(rgb, expected)
    assert(rgb[1] == expected[1] and rgb[2] == expected[2] and rgb[3] == expected[3])
end
beamjoy_communications_ui = { addHandler = function() end, send = function() end }
FS = { fileExists = function() return true end }
local originalOpen = io.open
io.open = function(path, mode)
    if not path:match("^/settings/beamjoy/ghostTraffic/.*_v7%.dae$") then return originalOpen(path, mode) end
    local data, position = "<COLLADA></COLLADA>", 0
    return {
        read = function(_, count)
            local chunk = data:sub(position + 1, position + count)
            position = position + #chunk
            return chunk
        end,
        seek = function(_, from, offset)
            assert(from == "set" or from == "end")
            position = (from == "end" and #data or 0) + (offset or 0)
            return position
        end,
        close = function() end,
    }
end
local receive
AddEventHandler = function(_, callback) receive = callback end
RemoveEventHandler = function() receive = nil end
local packet
jsonDecode = function() return packet end
local function drawSnapshot(rows, seq)
    packet = { "snapshot", 5, seq, 1, 1, rows }
    receive("snapshot")
end
local function last(event)
    for i = #tx, 1, -1 do if tx[i][1] == event then return tx[i] end end
end
local function count(event)
    local n = 0
    for _, packet in ipairs(tx) do if packet[1] == event then n = n + 1 end end
    return n
end

local statics = {}
MatrixF = function()
    return { setColumn = function(self, column, value)
        if column == 3 then self.position = value end
    end }
end
createObject = function(kind)
    assert(kind == "TSStatic")
    local obj = {
        setField = function() end, registerObject = function() end,
        setTransform = function(self, transform)
            local p = transform.position
            self.pos = vec3(p.x, p.y, p.z)
        end,
        setHidden = function(self, hidden)
            if hidden then ghostHides = ghostHides + 1 else ghostShows = ghostShows + 1 end
            self.hidden = hidden
        end,
        delete = function(self) self.deleted = true end,
    }
    statics[#statics + 1] = obj
    return obj
end
scenetree = { findObject = function() end }
beamjoy_ghostTrafficPool = require(base .. "Pool")
local service = require(base)
service.onInit()
local stock = { { model = "simple_traffic", config = "vivace_base", weight = 100 } }
rx.ghostTrafficState({ active = true, generation = 5, catalogConfirmed = true, catalog = stock,
    settings = { ghostMaxRealVehicles = 1, ghostRealPoolSize = 2 } })
rx.ghostTrafficPoolQuota(4, 25)
rx.ghostTrafficPoolQuota(5, 2)
local function tick(dt) service.onUpdate(dt, dt) end
camera = vec3(900, 900, 50)
local savedNearby = render.nearby
render.nearby = function() error("no pool scan without an own vehicle") end
beamjoy_ghostTrafficPool.update(1, nil, camera, true, true)
assert(spawns == 0, "pool update without a position ignores the camera argument")
tick(1)
assert(spawns == 0, "free camera cannot spawn pool vehicles")
render.nearby, camera = savedNearby, nil
player = vec3(5, 20, 10)
deferPermit = true
tick(1)
local request = assert(last("ghostTrafficPoolRequestSpawn"))
assert(spawns == 0, "quota alone does not authorize a native spawn")
rx.ghostTrafficPoolSpawnPermit(4, request[3], "old generation")
rx.ghostTrafficPoolSpawnPermit(5, request[3] - 1, "old request")
tick(0.1)
assert(spawns == 0, "stale permits do not authorize a native spawn")
rx.ghostTrafficPoolSpawnPermit(5, request[3], "permit:" .. request[3])
deferPermit = false
tick(1)
assert(spawns == 1 and marks == 1 and not last("ghostTrafficPoolRegister"), "only one unresolved spawn at a time")
publishVehicle(1, "1-0")
tick(0.1)
local owner = objects[1]
assert(owner.pos.z == -490 and owner.speed.x == 0 and owner:getActive() == true and owner.ai == 'ai.setMode("disabled")')
assert(not last("ghostTrafficPoolRegister"), "the slot is advertised after deactivation")
tick(0.01)
assert(owner:getActive() == false and owner.speed.x == 0)
assert(last("ghostTrafficPoolRegister")[3] == 0)
rx.ghostTrafficRealState(5, { serverVID = "1-0", active = false })
tick(1)
tick(1)
assert(spawns == 2 and marks == 2, "the spawn quota can exceed the active car limit")
publishVehicle(2, "1-1")
tick(0.1)
rx.ghostTrafficRealState(5, { serverVID = "1-1", active = false })
for _ = 1, 4 do tick(1) end
assert(spawns == 2, "steady quota does not spawn repeatedly")
local parkedPosition = owner.pos
player, camera = nil, vec3(900, 900, 50)
render.nearby = function() error("no pool scan without an own vehicle") end
tick(1)
assert(spawns == 2 and objects[1] == owner and owner.pos == parkedPosition and objects[2],
    "temporary focus loss with the same quota leaves parked slots in place")
render.nearby, player, camera = savedNearby, vec3(5, 20, 10), nil

-- Verify collectVehicles relies on veh:getActive() and beamjoy_vehicles.vehicles[vid].isAi.
do
    local realPlayer = makeVehicle(50, vec3(70, 20, 10))
    local aiCar = makeVehicle(51, vec3(80, 20, 10))
    local inactiveCar = makeVehicle(52, vec3(90, 20, 10))
    inactiveCar:setActive(0)
    local deepCar = makeVehicle(53, vec3(100, 20, -250))
    ids[50], records["9-0"] = "9-0", { gameVehicleID = 50, ownerID = 9, serverVehicleString = "9-0" }
    ids[51], records["9-1"] = "9-1", { gameVehicleID = 51, ownerID = 9, serverVehicleString = "9-1" }
    beamjoy_vehicles.vehicles[50] = { isAi = false }
    beamjoy_vehicles.vehicles[51] = { isAi = true }
    assert(realPlayer.active == nil and aiCar.active == nil, "mocks must not expose fake .active field")
    local collected = beamjoy_ghostTrafficPool.collectVehicles(true)
    local foundPlayer, foundAi, foundBad = false, false, false
    for _, obs in ipairs(collected) do
        if obs.x == 70 then foundPlayer = obs.playerId == 9 end
        if obs.x == 80 then foundAi = obs.playerId == nil end
        if obs.x == 90 or obs.x == 100 then foundBad = true end
    end
    assert(foundPlayer and foundAi and not foundBad, "collectVehicles reads getActive() and beamjoy_vehicles.vehicles[id].isAi")
    realPlayer:delete(); aiCar:delete(); inactiveCar:delete(); deepCar:delete()
    ids[50], ids[51], records["9-0"], records["9-1"] = nil, nil, nil, nil
    beamjoy_vehicles.vehicles[50], beamjoy_vehicles.vehicles[51] = nil, nil
end

rx.ghostTrafficRealState(5, { serverVID = "2-0", active = false })
local remote = makeVehicle(20, vec3(25, 20, -490))
publishVehicle(20, "2-0")
tick(0.1)
assert(remote:getActive() == false, "a parked notification survives remote spawn delay")
local row1, row2 = { 100, 250, 200, 90, 90, 0 }, { 101, 400, 200, 90, 570, 0 }
drawSnapshot({ row1, row2 }, 1)
rx.ghostTrafficPoolAvailability(5, 0)
rx.ghostTrafficPoolAvailability(4, 2)
tick(0.5)
assert(#statics == 2 and not last("ghostTrafficPromote"), "no active capacity suppresses ordinary requests even with parked cars")
rx.ghostTrafficPoolAvailability(5, 1)
local blocker = makeVehicle(21, vec3(26, 20, 10))
local secondBlocker = makeVehicle(22, vec3(50, 20, 10))
tick(0.35)
assert(not last("ghostTrafficPromote"), "both candidates are within 16 m of a real car")
blocker:delete()
secondBlocker:delete()
local aheadBlocker = makeVehicle(23, vec3(62, 20, 10))
aheadBlocker.speed.x = 0
local nearSide = makeVehicle(24, vec3(25, 34, 10))
tick(0.35)
assert(not last("ghostTrafficPromote"), "16 m radius and 28 m forward stationary check block both candidates")
aheadBlocker:delete()
nearSide:delete()
tick(0.35)
assert(count("ghostTrafficPromote") == 1 and last("ghostTrafficPromote")[3] == 100)
tick(0.36)
tick(0.36)
assert(count("ghostTrafficPromote") == 1, "global cooldown also applies to different IDs")
tick(0.36)
assert(count("ghostTrafficPromote") == 2 and last("ghostTrafficPromote")[3] == 101)
tick(1.1)
assert(count("ghostTrafficPromote") == 2, "both IDs still have a per-ghost cooldown")
drawSnapshot({ row1, row2 }, 2)
tick(1.9)
assert(count("ghostTrafficPromote") == 3 and last("ghostTrafficPromote")[3] == 100)
local oldHide = ghostHides
local savedClosest, savedProfile = roads.closest, roads.profile
roads.closest = function() return nil end
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = true, pose = row1, lease = 1 })
tick(0.01)
assert(remote:getActive() == false and ghostHides == oldHide, "observer waits for a road before waking the parked car")
roads.closest = savedClosest
do
    local savedNodes = nodes
    nodes = {
        nearer = { pos = vec3(100, 31.5, 11), links = { nearEnd = { oneWay = true } } },
        nearEnd = { pos = vec3(-100, 31.5, 11) },
        farther = { pos = vec3(-100, 32.5, 13), links = { farEnd = { oneWay = true } } },
        farEnd = { pos = vec3(100, 32.5, 13) },
    }
    assert(roads.build())
    assert(roads.closest(25, 20, 1, 0, 12).from == "nearer"
        and roads.closest(25, 20, 1, 0, 25).from == "farther",
        "the wider search prefers the farther edge because of its heading")
    roads.profile = function(edge) return edge.a.z end
    trace = {}
    tick(0.01)
    assert(table.concat(trace, ",") == "activate,hide,reset,teleport", "observer hides the mesh before placing the parked car")
    assert(remote:getActive() == true and remote.pos.y == 20 and remote.pos.z == 11
        and ghostHides == oldHide and remote.alpha == 0, "observer uses the 12 m edge and keeps the shell during the wake")
    nodes, roads.profile = savedNodes, savedProfile
    assert(roads.build())
end
trace = {}
tick(0.01)
assert(#trace == 0, "observer wakes the same physical object only once")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = false, pose = row1 })
assert(remote:getActive() == false and remote.alpha == 1)
tick(0.01)
assert(render.getHandoffPose(100) and #statics == 2, "demotion restores the pooled ghost")

-- An already active, rematerialized remote can still be underground.
remote = makeVehicle(20, vec3(25, 20, -490))
rx.ghostTrafficPoolRemove(5, "2-0")
roads.profile = function() roads.profile = savedProfile end
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = true, pose = row1, lease = 2 })
tick(0.01)
assert(remote:getActive() == true and remote.pos.z == 10, "observer falls back to the exact road edge height")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = false, pose = row1 })
tick(0.01)

oldHide = ghostHides
remote = makeVehicle(20, vec3(25, 20, 0 / 0))
rx.ghostTrafficPoolRemove(5, "2-0")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = true, pose = row1, lease = 3 })
trace = {}
tick(0.01)
assert(table.concat(trace, ",") == "hide" and ghostHides == oldHide, "NaN is neither a parking depth nor a valid pose")
remote.pos = vec3(0, 0, 0)
tick(0.01)
assert(ghostHides == oldHide, "an unresolved zero pose does not hide the ghost")
remote.pos = vec3(25, 20, 10)
remote.speed = vec3(0, 0, 0)
tick(0.01)
assert(ghostHides == oldHide and remote.alpha == 0, "a valid but stationary remote pose leaves the shell visible")
tick(0.25)
assert(ghostHides == oldHide + 1 and remote.alpha == 1, "a stationary remote car becomes visible at the handoff deadline")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = false, pose = row1 })
assert(remote:getActive() == false)
local oldShow = ghostShows
tick(0.01)
assert(ghostShows > oldShow and #statics == 2, "demotion restores the pooled ghost")

-- A failed road lookup must leave the owner parked, and a later demotion must park it again.
roads.closest = function() return nil end
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = row2, lease = 2 })
tick(0.01)
assert(owner:getActive() == false and owner.pos.z == -490, "failed surface lookup never activates owner underground")
owner:setActive(1)
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = row2 })
assert(owner:getActive() == true and owner.pos.z == -490, "demotion re-parks an owner that woke while marked parked")
tick(0.01)
assert(owner:getActive() == false)
roads.closest = savedClosest
oldHide = ghostHides
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = row2, lease = 3 })
trace = {}
tick(0.01)
assert(table.concat(trace, ",") == "activate,hide,reset,teleport")
assert(owner:getActive() == true and owner.pos.z == 10 and owner.speed.x == 0 and owner.alpha == 0)
assert(ghostHides == oldHide, "ghost shell stays visible while hidden real car settles")
tick(0.04)
assert(inserted == 0 and not last("ghostTrafficPromoteAck") and owner.speed.x == 0 and owner.alpha == 0 and ghostHides == oldHide)
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = row2 })
assert(owner.alpha == 1 and owner.speed.x == 0 and owner.pos.z == -490 and owner:getActive() == true)
assert(render.getPose(101).speed == row2[5] / 10, "demotion during launch keeps the snapshot speed instead of the reset velocity")
tick(0.11)
assert(owner:getActive() == false and inserted == 0 and not last("ghostTrafficPromoteAck"), "early demote cancels phase two")

do
    render.reset()
    local fastPose = { 101, 400, 200, 90, 200, 0 }
    for _, scenario in ipairs({
        { roadZ = 10.5, x = 42.4, z = 10.5 },
        { x = 40, z = 10 },
        { roadZ = 12, x = 40, z = 10 },
    }) do
        roads.closest = function(x, y, hx, hy, radius)
            if radius ~= 25 then return end
            if x <= 40 then return { height = 10, dz = 0.1 } end
            if scenario.roadZ then return { height = scenario.roadZ, dz = 0.15 } end
        end
        roads.profile = function(edge, s, lane)
            if edge.height then return edge.height end
            return savedProfile(edge, s, lane)
        end
        rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = fastPose, lease = 3 })
        tick(0.01)
        assert(math.abs(owner.pos.x - scenario.x) < 1e-6 and owner.pos.y == 20 and owner.pos.z == scenario.z,
            "owner settles at the shell's launch point when the road continues at a safe height")
        assert(placementDirection.z == (scenario.x > 40 and -0.15 or -0.1),
            "owner pitches to match the accepted placement edge")
        rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = fastPose })
        tick(0.01)
    end
    roads.closest, roads.profile = savedClosest, savedProfile
end

drawSnapshot({ row1, row2 }, 3)
tick(0.01)
oldHide = ghostHides
local savedSetShell = render.setShell
local shellCalls = {}
render.setShell = function(id, x, y, z, hx, hy, cfgIdx)
    shellCalls[#shellCalls + 1] = { id = id, x = x, cfgIdx = cfgIdx }
    return savedSetShell(id, x, y, z, hx, hy, cfgIdx)
end
local shellPose = { row2[1], row2[2], row2[3], row2[4], row2[5], 2 }
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = shellPose, lease = 4 })
tick(0.01)
assert(owner.alpha == 0 and shellCalls[#shellCalls] and shellCalls[#shellCalls].x ~= nil, "shell attaches during stabilization")
assert(shellCalls[1].cfgIdx == 2, "initial shell uses the server pose config")
tick(0.01)
assert(#shellCalls > 1 and shellCalls[#shellCalls].cfgIdx == 2, "shell updates use the server pose config")
-- Losing the BeamMP record mid-stabilization must clear the shell and restore mesh alpha.
records["1-0"].isSpawned = false
tick(0.01)
assert(owner.alpha == 1 and shellCalls[#shellCalls].id == 101 and shellCalls[#shellCalls].x == nil,
    "lost vehicle mid-stabilization clears shell and restores alpha")
records["1-0"].isSpawned = true
render.setShell = savedSetShell
tick(0.01)
tick(0.01)
tick(0.05)
assert(owner.alpha == 0 and owner.speed.x == 0 and ghostHides == oldHide)
tick(0.05)
assert(owner.alpha == 0 and owner.speed.x == 0 and ghostHides == oldHide, "owner waits beyond 0.10 seconds with shell visible")
tick(0.021)
assert(owner.alpha == 1 and ghostHides == oldHide + 1 and owner.speed.x == 25 and owner.ai == 'ai.setMode("traffic")')
assert(placementDirection.z == 0 and owner.speed.z == 0, "flat roads keep level placement and horizontal launch")
assert(inserted == 1 and drivers[1].enableRespawn == false)
local ack = last("ghostTrafficPromoteAck")
assert(ack[2] == 5 and ack[3] == 101 and ack[4] == "1-0" and ack[5] == 4 and ack[6] == 10)
-- Non-zero restHeight from initialNodePosBB offsets placement above roadZ.
owner = makeVehicle(1, vec3(25, 20, -490))
owner.initialNodePosBB = { minExtents = vec3(0, 0, -0.35) }
owner.getInitialNodePosition = function() return vec3(0, 0, 0.05) end
tick(0.01)
assert(math.abs(owner.pos.z - 10.40) < 1e-6, "placeOnRoad uses non-zero restHeight from initialNodePosBB")
assert(owner.alpha == 0 and owner.speed.x == 0)
tick(0.13)
assert(owner.alpha == 1 and owner.speed.x == 25)
-- A rematerialized owner gets a fresh physics reset and reveal delay and keeps measured restHeight.
owner = makeVehicle(1, vec3(25, 20, -490))
local launchEdge = savedClosest(40, 20, 1, 0, 12)
launchEdge.dz = 0.15
tick(0.01)
assert(math.abs(owner.pos.z - 10.40) < 1e-6, "rematerialized owner reuses cached restHeight")
assert(owner.alpha == 0 and owner.speed.x == 0)
assert(placementDirection.z == -0.15, "sloped placement passes negative z to quatFromDir")
launchEdge.dz = 0
tick(0.13)
local velocity = owner.speed
assert(owner.alpha == 1 and math.abs(velocity.z - 0.15 * 25 / math.sqrt(1 + 0.15 ^ 2)) < 1e-6,
    "the delayed launch uses the slope saved at placement")
assert(math.abs(math.sqrt(velocity.x ^ 2 + velocity.y ^ 2 + velocity.z ^ 2) - 25) < 1e-6,
    "sloped launch preserves the total applied speed")
do
    local launchPose = { 101, 400, 200, 90, 200, 0 }
    local scenarios = {
        { label = "real leader at 24 m", gap = 24, vx = 20, expected = 20 },
        { label = "real leader at 15 m", gap = 15, vx = 20, expected = 20 },
        { label = "nearly matching real leader", gap = 16, vx = 19, expected = 19 },
        { label = "faster real leader", gap = 15, vx = 25, expected = 20 },
        { label = "real leader at unsafe spacing", gap = 7, vx = 20, expected = 0 },
        { label = "stationary real car at 24 m", gap = 24, vx = 0, expected = 10 },
        { label = "stationary real car within 16 m", gap = 13, vx = 0, expected = 0 },
        { label = "slow real leader", gap = 15, vx = 5, expected = 5 },
        { label = "oncoming real car", gap = 15, vx = -20, expected = 0 },
        { label = "diagonally crossing real car", gap = 15, vx = 20, vy = 20, expected = 0 },
        { label = "real car without velocity", gap = 15, expected = 0 },
        { label = "real car with NaN velocity", gap = 15, vx = 0 / 0, expected = 0 },
        { label = "ghost leader at 24 m", gap = 24, yaw = 90, speed = 20, expected = 20 },
        { label = "ghost leader at 15 m", gap = 15, yaw = 90, speed = 20, expected = 20 },
        { label = "slow ghost leader", gap = 15, yaw = 90, speed = 5, expected = 5 },
        { label = "oncoming ghost", gap = 15, yaw = 270, speed = 20, expected = 0 },
        { label = "diagonally crossing ghost", gap = 15, yaw = 45, speed = 30, expected = 0 },
        { label = "ghost without speed", gap = 15, yaw = 90, expected = 0 },
        { label = "ghost with NaN speed", gap = 15, yaw = 90, speed = 0 / 0, expected = 0 },
        { label = "clear road above the launch ceiling", expected = 25 },
    }
    for index, scenario in ipairs(scenarios) do
        owner = makeVehicle(1, vec3(25, 20, -490))
        rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true,
            pose = scenario.gap and launchPose or row2, lease = 4 + index })
        tick(0.01)
        assert(owner.alpha == 0, scenario.label .. ": owner settles before launch")
        local obstacle
        if scenario.yaw then
            local pose = { x = owner.pos.x + scenario.gap, y = 20, yaw = scenario.yaw, speed = scenario.speed }
            render.nearby = function()
                return { { id = 202, pose = pose, distance = scenario.gap ^ 2 } }
            end
        elseif scenario.gap then
            obstacle = makeVehicle(21, vec3(owner.pos.x + scenario.gap, 20, 10))
            if scenario.vx then
                obstacle.speed = vec3(scenario.vx, scenario.vy or 0, 0)
            else
                obstacle.getVelocity = function() return nil end
            end
        end
        tick(0.13)
        assert(owner.alpha == 1 and math.abs(owner.speed.x - scenario.expected) < 1e-6,
            string.format("%s: expected launch at %.1f m/s, got %.1f", scenario.label, scenario.expected, owner.speed.x))
        if obstacle then obstacle:delete() end
        render.nearby = savedNearby
    end
end
-- capReal responds to active real vehicles ahead and restores legal speed mode once clear.
local aheadCar = makeVehicle(25, vec3(52, 20, 10))
aheadCar.speed.x = 0
owner.pos = vec3(40, 20, 10)
owner.speed.x = 12
tick(0.15)
assert(owner.ai and owner.ai:find('ai.setSpeedMode("limit")', 1, true), "capReal limits active AI behind a stopped vehicle")
aheadCar:delete()
tick(0.2)
tick(0.7)
assert(owner.ai == 'ai.setSpeedMode("legal")', "capReal restores legal speed mode once clear")

-- Intersection non-deadlock: real AI at (-7, 0) along +X must NOT be stopped by a yielding
-- crossing ghost at (0, -2) along +Y; ghost yields in sim, real passes, then ghost advances.
do
    local crossNodes = {
        wx = { pos = vec3(-40, 0, 10), radius = 4, links = { ex = { inNode = "wx", oneWay = true } } },
        ex = { pos = vec3(40, 0, 10), radius = 4 },
        sy = { pos = vec3(0, -40, 10), radius = 4, links = { ny = { inNode = "sy", oneWay = true } } },
        ny = { pos = vec3(0, 40, 10), radius = 4 },
    }
    local savedNodes = nodes
    nodes = crossNodes
    assert(roads.build())
    sim.reset()
    sim.restore({ { 200, 0, -20, 0, 0, 0 } })
    sim.setObstacles({ { x = -7, y = 0, hx = 1, hy = 0, speed = 10, vx = 10, vy = 0 } })
    sim.advance(0.15)
    assert(sim.snapshot()[1][5] == 0, "crossing ghost yields to the real AI car")
    drawSnapshot({ { 200, 0, -20, 0, 0, 0 } }, 3)
    owner.pos = vec3(-7, 0, 10)
    owner.speed.x = 10
    owner.ai = 'ai.setMode("traffic")'
    tick(0.15)
    assert(owner.ai == 'ai.setMode("traffic")', "capReal does not stop real AI for a yielding crossing ghost")
    -- Once real AI clears the crossing, the ghost accelerates through y > 0.
    sim.setObstacles({ { x = 15, y = 0, hx = 1, hy = 0, speed = 10, vx = 10, vy = 0 } })
    for _ = 1, 20 do sim.advance(0.15) end
    assert(sim.snapshot()[1][3] > 0, "ghost clears the intersection after the real AI passes")

    -- Oblique crossing (yaw = 28 deg -> dot ~= 0.47, inside former [0.45, 0.50) dead zone):
    -- ghost yields to real AI at (-6.5, 0), and capReal must NOT stop the real AI.
    local obliqueNodes = {
        wx = { pos = vec3(-40, 0, 10), radius = 4, links = { ex = { inNode = "wx", oneWay = true } } },
        ex = { pos = vec3(40, 0, 10), radius = 4 },
        sa = { pos = vec3(-1.6 - 20 * math.sin(math.rad(28)), -3.1 - 20 * math.cos(math.rad(28)), 10), radius = 4,
            links = { na = { inNode = "sa", oneWay = true } } },
        na = { pos = vec3(-1.6 + 20 * math.sin(math.rad(28)), -3.1 + 20 * math.cos(math.rad(28)), 10), radius = 4 },
    }
    nodes = obliqueNodes
    assert(roads.build())
    sim.reset()
    sim.restore({ { 201, -16, -31, 28, 0, 0 } })
    sim.setObstacles({ { x = -6.5, y = 0, hx = 1, hy = 0, speed = 10, vx = 10, vy = 0 } })
    sim.advance(0.15)
    assert(sim.snapshot()[1][5] == 0, "oblique crossing ghost yields to the real AI car")
    drawSnapshot({ { 201, -16, -31, 28, 0, 0 } }, 4)
    owner.pos = vec3(-6.5, 0, 10)
    owner.speed.x = 10
    owner.ai = 'ai.setMode("traffic")'
    tick(0.15)
    assert(owner.ai == 'ai.setMode("traffic")', "capReal does not stop real AI for an oblique yielding ghost (dot ~= 0.47)")
    sim.setObstacles({ { x = 15, y = 0, hx = 1, hy = 0, speed = 10, vx = 10, vy = 0 } })
    for _ = 1, 20 do sim.advance(0.15) end
    assert(sim.snapshot()[1][3] > 0, "oblique ghost clears after real AI passes")

    -- Fork/junction at (0, 0): ghost at (-7, 0) ahead of real AI at (-11, 0) along +X must NOT yield backwards.
    local forkNodes = {
        a = { pos = vec3(-40, 0, 10), radius = 4, links = { b = { inNode = "a", oneWay = true } } },
        b = { pos = vec3(0, 0, 10), radius = 4, links = { c = { inNode = "b", oneWay = true }, d = { inNode = "b", oneWay = true } } },
        c = { pos = vec3(40, 0, 10), radius = 4 },
        d = { pos = vec3(0, 40, 10), radius = 4 },
    }
    nodes = forkNodes
    assert(roads.build())
    sim.reset()
    sim.restore({ { 202, -70, 0, 90, 0, 0 } })
    sim.setObstacles({ { x = -11, y = 0, hx = 1, hy = 0, speed = 5, vx = 5, vy = 0 } })
    for _ = 1, 15 do sim.advance(0.15) end
    assert(sim.snapshot()[1][2] > -40 and sim.snapshot()[1][5] > 0, "ghost ahead of a real car at a fork keeps driving instead of yielding backwards")

    nodes = savedNodes
    assert(roads.build())
    sim.reset()
    drawSnapshot({ row1, row2 }, 5)
end

rx.ghostTrafficPoolQuota(5, 1)
tick(0.35)
assert(not objects[2] and objects[1], "quota reductions delete only idle owned vehicles")
player = vec3(300, 20, 10)
tick(1)
assert(count("ghostTrafficDemote") == 1 and last("ghostTrafficDemote")[3] == 101)
for _ = 1, 3 do tick(1) end
tick(0.5)
assert(count("ghostTrafficDemote") == 1, "observer proximity can keep the lease without repeated demote requests")
tick(0.51)
assert(count("ghostTrafficDemote") == 1, "demote cooldown enforces at least 4.5 seconds margin")
tick(0.5)
assert(count("ghostTrafficDemote") == 2, "the same slot can request demotion after 4.5 seconds")
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = row2 })
assert(owner:getActive() == true and owner.pos.z == -490 and owner.speed.x == 0 and owner.ai == 'ai.setMode("disabled")')
tick(0.01)
assert(owner:getActive() == false and not drivers[1])
assert(spawns == 2, "promotions and demotions reuse existing vehicles")

assert(roads.build())
sim.restore({ row1 })
rx.ghostTrafficHostAssign({ generation = 5, lastSnapshot = { row1 }, foci = { {1, 10, 20} } })
-- Restore the host snapshot through its regular update before sending pause and resume.
jsonEncode = function() return "[]" end
TriggerServerEvent = function() end
tick(0.01)
rx.ghostTrafficSimPause(5, 100)
local position = sim.snapshot()[1][2]
sim.advance(1)
assert(sim.snapshot()[1][2] == position, "paused car stays in the snapshot without advancing")
rx.ghostTrafficSimResume(5, 100, 550, 200, 90, 70)
assert(sim.snapshot()[1][2] > position and sim.snapshot()[1][5] == 70)
position = sim.snapshot()[1][2]
sim.advance(0.1)
assert(sim.snapshot()[1][2] > position, "resumed car advances on its new lane")

local hostObstacle = makeVehicle(21, vec3(60, 20, 10))
hostObstacle.speed.x = 0
local function stoppedAtObstacle()
    rx.ghostTrafficSimPause(5, 100)
    -- Refresh obstacles before the ghost rejoins the lane, then let it complete a slice.
    for _ = 1, 4 do tick(0.02) end
    rx.ghostTrafficSimResume(5, 100, 550, 200, 90, 70)
    for _ = 1, 8 do tick(0.02) end
    for _, row in ipairs(sim.snapshot()) do
        if row[1] == 100 then return row[2] == 550 and row[5] == 0 end
    end
end
assert(stoppedAtObstacle(), "host reads active vehicles from the scene")
hostObstacle:delete()
packet = { "foci", 5, 1, 1, 1, { { 2, 60, 20 } } }
receive("foci")
assert(stoppedAtObstacle(), "host also uses foci with no scene vehicle")

service.onClientEndMission()
assert(owner.deleted and not next(drivers) and not next(sim.snapshot()))
for _, object in ipairs(statics) do assert(object.deleted) end
local late = makeVehicle(21, vec3(30, 20, 10))
publishVehicle(21, "2-0")
service.onUpdate(1, 1)
assert(late:getActive() == true, "clear drops old parked server IDs")
service.onExtensionUnloaded()
assert(not receive and not next(rx), "unload removes pool and simulation handlers")

do
    local pool, gen = beamjoy_ghostTrafficPool, 6
    service.onInit()
    player = vec3(5, 20, 10)
    rx.ghostTrafficState({ active = true, generation = gen, catalogConfirmed = true, catalog = stock })
    rx.ghostTrafficPoolQuota(gen, 1)
    tick(1)
    local car = assert(objects[spawns])
    publishVehicle(car.id, "6-0")
    tick(0.1)
    tick(0.01)
    rx.ghostTrafficRealState(gen, { serverVID = "6-0", active = false })
    rx.ghostTrafficRealState(gen, { serverVID = "6-0", active = true, ghostId = 100, pose = row1, lease = 1 })
    tick(0.01)
    tick(0.13)
    assert(car.alpha == 1 and car:getActive(), "test requires a revealed owned REAL car")

    local blocker = makeVehicle(22, vec3(52, 20, 10))
    blocker.speed.x = 0
    car.pos, car.speed.x = vec3(40, 20, 10), 12
    local positionReads, scans = 0, 0
    blocker.getPosition = function(self)
        positionReads = positionReads + 1
        return self.pos
    end
    local nearby = render.nearby
    render.nearby = function(pos, radius)
        if pos == player then scans = scans + 1 end
        return nearby(pos, radius)
    end
    local poolUpdate, setObstacles = pool.update, sim.setObstacles
    local collected, obstacles
    pool.update = function(...)
        collected = poolUpdate(...)
        return collected
    end
    sim.setObstacles = function(list)
        obstacles = list
        setObstacles(list)
    end
    rx.ghostTrafficHostAssign({ generation = gen, lastSnapshot = {}, foci = { { 2, 90, 20 } } })
    tick(0.25)
    assert(scans == 1 and car.ai:find('ai.setSpeedMode("limit")', 1, true), "scan and caps both run")
    assert(positionReads == 1, "caps, scan and the first host slice share one scene collection")
    assert(collected and obstacles and #obstacles == #collected + 1, "focus without a scene car stays out of the pool list")
    for index, vehicle in ipairs(collected) do
        assert(vehicle.vehId and obstacles[index] == vehicle, "simulation retains each measured vehicle")
    end
    assert(obstacles[#obstacles].x == 90 and obstacles[#obstacles].y == 20, "simulation still sees the synthetic focus")

    local firstCollection = collected
    blocker.pos = vec3(54, 20, 10)
    tick(0.25)
    assert(positionReads == 2 and collected and collected ~= firstCollection,
        "the next pool update reads fresh positions even outside the obstacle slice")

    camera, player = player, nil
    tick(0.25)
    assert(positionReads == 2 and collected == nil, "frames without caps, scan or an obstacle slice skip collection")
    rx.ghostTrafficHostAssign({ generation = gen, lastSnapshot = {}, foci = {} })
    tick(0.25)
    assert(positionReads == 3 and collected == nil,
        "the first host slice collects obstacles when the pool has no focus")
    player, camera = camera, nil

    pool.update, sim.setObstacles, render.nearby = poolUpdate, setObstacles, nearby
    blocker:delete()
    service.onExtensionUnloaded()
end

-- PR A seamless polish regressions: spin/quiet/hold/rev, paint sync, hidden repair, learnPose, player takeover.
do
    local function makePolishVehicle(id, pos)
        local v = makeVehicle(id, pos)
        v.cmds = {}
        v.resets = {}
        v.flexResets = 0
        v.paintCalls = {}
        v.up = vec3(0, 0, 1)
        v.getDirectionVectorUp = function(self) return self.up end
        v.requestReset = function(self, mode)
            self.resets[#self.resets + 1] = mode
            self.speed = vec3(0, 0, 0)
            trace[#trace + 1] = mode == RESET_ALL and "reset_all" or "reset"
        end
        v.resetBrokenFlexMesh = function(self)
            self.flexResets = self.flexResets + 1
            trace[#trace + 1] = "flex_reset"
        end
        v.setMetallicPaintData = function(self, data)
            self.paintCalls[#self.paintCalls + 1] = data
            self.paintData = data
        end
        v.queueLuaCommand = function(self, cmd)
            self.ai = cmd
            self.cmds[#self.cmds + 1] = cmd
        end
        return v
    end

    local function hasCmd(v, needle, startIdx)
        for i = startIdx or 1, #v.cmds do
            if v.cmds[i]:find(needle, 1, true) then return i end
        end
        return nil
    end

    RESET_ALL = 15
    ColorF = function(r, g, b, a)
        return { asLinear4F = function() return { r, g, b, a } end }
    end
    createVehiclePaint = function(base, finish)
        return {
            baseColor = { base.x, base.y, base.z, base.w },
            metallic = finish[1],
            roughness = finish[2],
            clearcoat = finish[3],
            clearcoatRoughness = finish[4],
        }
    end
    map.objects = {}

    local savedSpawn = spawn.spawnVehicle
    local nextId = 300
    spawn.spawnVehicle = function(model, config, pos, _, options)
        nextId = nextId + 1
        return makePolishVehicle(nextId, pos)
    end

    objects, records, ids, drivers, tx, rx = {}, {}, {}, {}, {}, {}
    beamjoy_vehicles.vehicles = {}
    service.onInit()
    rx.ghostTrafficState({ active = true, generation = 7, catalogConfirmed = true, catalog = stock })
    rx.ghostTrafficPoolQuota(7, 1)
    player = vec3(5, 20, 10)
    tick(1)
    local car = objects[301]
    assert(car, "polish test spawned a pool vehicle")
    publishVehicle(301, "7-0")
    tick(0.1)
    tick(0.01)
    assert(car:getActive() == false and car.pos.z == -490)
    rx.ghostTrafficRealState(7, { serverVID = "7-0", active = false })

    -- 1. SPIN_CMD / QUIET_CMD / HOLD_OFF_CMD / WORN_CMD + revLater at 0.1 / 0.5 / 1.2s + paint sync.
    local fastRow = { 100, 250, 200, 90, 120, 0 } -- 12 m/s
    rx.ghostTrafficRealState(7, { ghostId = 100, serverVID = "7-0", active = true, pose = fastRow, lease = 1 })
    tick(0.01)
    assert(car.alpha == 0 and #car.paintCalls == 1, "promote paints the vehicle before reveal")
    local p1 = car.paintCalls[1][1].baseColor
    assertPaint(p1, render.pickPaint(100))
    local mark = #car.cmds + 1
    tick(0.13)
    assert(car.alpha == 1 and car.ai == 'ai.setMode("traffic")')
    assert(hasCmd(car, "applyForceVector", mark), "phase two emits SPIN_CMD for moving car")
    assert(hasCmd(car, "particlefilter.gtEmit", mark), "phase two emits QUIET_CMD")
    assert(hasCmd(car, "arcadeAutoBrakeAVThreshold", mark), "phase two emits HOLD_OFF_CMD")
    assert(hasCmd(car, "onRealWorn", mark), "phase two emits WORN_CMD")

    -- revLater schedule: 0.1, 0.5, 1.2s.
    mark = #car.cmds + 1
    tick(0.08)
    assert(not hasCmd(car, "powertrain", mark), "REV_CMD does not fire before 0.1s")
    tick(0.03)
    assert(hasCmd(car, "powertrain", mark), "REV_CMD fires at 0.1s")
    mark = #car.cmds + 1
    tick(0.37)
    assert(not hasCmd(car, "powertrain", mark), "second REV_CMD waits for 0.5s")
    tick(0.04)
    assert(hasCmd(car, "powertrain", mark), "second REV_CMD fires at 0.5s")
    mark = #car.cmds + 1
    tick(0.66)
    assert(not hasCmd(car, "powertrain", mark), "final REV_CMD waits for 1.2s")
    tick(0.06)
    assert(hasCmd(car, "powertrain", mark), "final REV_CMD fires at 1.2s")
    assert(hasCmd(car, 'rawset(_G, "__bjGtHoldV", nil)', mark), "final REV step emits HOLD_ON_CMD")
    assert(hasCmd(car, "particlefilter.nodeCollision = particlefilter.gtEmit", mark), "final REV step restores particlefilter")

    -- Demote and re-promote another ghost of the same color.
    local samePaintId = 101
    while render.pickPaint(samePaintId) ~= render.pickPaint(100) do samePaintId = samePaintId + 1 end
    car.pos, car.speed = vec3(31, 20, 10), vec3(14, 0, 0)
    rx.ghostTrafficRealState(7, { ghostId = 100, serverVID = "7-0", active = false, pose = fastRow })
    local demoted = render.getPose(100)
    assert(math.abs(demoted.x - 31) < 1e-6 and demoted.y == 20 and demoted.yaw == 90 and demoted.speed == 14,
        "owner demotion uses the live unparked position and speed before parking")
    tick(0.01)
    assert(car:getActive() == false)
    -- The next snapshot drops the old ghost from this isolated paint fixture.
    render.receive({})
    rx.ghostTrafficRealState(7, { ghostId = samePaintId, serverVID = "7-0", active = true, pose = fastRow, lease = 2 })
    tick(0.01)
    assert(#car.paintCalls == 1, "same palette index skips redundant repaint")
    tick(0.13)
    -- Early demote before 0.1s cancels pending REV_CMD and forces HOLD_ON + QUIET_RESTORE on park.
    mark = #car.cmds + 1
    rx.ghostTrafficRealState(7, { ghostId = samePaintId, serverVID = "7-0", active = false, pose = fastRow })
    assert(hasCmd(car, 'rawset(_G, "__bjGtHoldV", nil)', mark), "park restores arcadeAutoBrakeAVThreshold immediately")
    assert(hasCmd(car, "particlefilter.nodeCollision = particlefilter.gtEmit", mark), "park restores particlefilter immediately")
    assert(car.ai == 'ai.setMode("disabled")')
    tick(0.01)
    mark = #car.cmds + 1
    tick(1.5)
    assert(not hasCmd(car, "powertrain", mark), "early demote cancels all pending REV_CMD calls")

    -- A different color repaints. Also verify quietOnly restore for a slow car (<= 3 m/s).
    render.reset()
    local slowRow = { 101, 250, 200, 90, 20, 0 } -- 2 m/s
    rx.ghostTrafficRealState(7, { ghostId = 101, serverVID = "7-0", active = true, pose = slowRow, lease = 3 })
    tick(0.01)
    assert(#car.paintCalls == 2, "different palette index repaints")
    local p2 = car.paintCalls[2][1].baseColor
    assertPaint(p2, render.pickPaint(101))
    mark = #car.cmds + 1
    tick(0.13)
    assert(hasCmd(car, "applyForceVector", mark), "speed 2 m/s (> 1) still emits SPIN_CMD")
    assert(not hasCmd(car, "arcadeAutoBrakeAVThreshold", mark), "speed 2 m/s (<= 3) skips HOLD_OFF_CMD")
    mark = #car.cmds + 1
    tick(1.25)
    assert(not hasCmd(car, "powertrain", mark), "speed 2 m/s skips REV_CMD")
    assert(hasCmd(car, "particlefilter.nodeCollision = particlefilter.gtEmit", mark), "quietOnly restore runs after 1.2s")

    -- 2. learnPose steady window: stop -> 0.3s driving must NOT change hOff; >= 1.0s continuous MUST change hOff.
    local baseZ = 10
    -- Stop for >1s after promote so steadySince stays nil.
    car.pos = vec3(25, 20, baseZ + 0.5)
    car.speed = vec3(0, 0, 0)
    for _ = 1, 5 do tick(0.3) end
    -- Drive at 8 m/s for only 0.6s (< 1.0s continuous steady window): must NOT learn yet.
    car.speed = vec3(8, 0, 0)
    tick(0.3) -- starts steadySince
    tick(0.3) -- elapsed 0.3s < 1.0s
    tick(0.3) -- elapsed 0.6s < 1.0s
    rx.ghostTrafficRealState(7, { ghostId = 101, serverVID = "7-0", active = false, pose = slowRow })
    tick(0.01)
    render.reset()
    rx.ghostTrafficRealState(7, { ghostId = 101, serverVID = "7-0", active = true, pose = fastRow, lease = 4 })
    tick(0.01)
    assert(math.abs(car.pos.z - baseZ) < 1e-6, "learnPose must NOT change hOff after only 0.6s of driving following a stop")
    tick(0.13)
    -- Now drive steadily at 8 m/s for >= 1.0s continuous.
    car.pos = vec3(25, 20, baseZ + 0.5)
    car.speed = vec3(8, 0, 0)
    for _ = 1, 20 do tick(0.3) end
    rx.ghostTrafficRealState(7, { ghostId = 101, serverVID = "7-0", active = false, pose = slowRow })
    tick(0.01)
    render.reset()
    -- Re-promote to inspect learned placement height.
    rx.ghostTrafficRealState(7, { ghostId = 102, serverVID = "7-0", active = true, pose = fastRow, lease = 5 })
    tick(0.01)
    local learnedUp = car.pos.z - baseZ
    assert(learnedUp > 0.2 and learnedUp <= 0.65, "learnPose raises hOff gently within upper clamp 0.65 after steady >= 1.0s")
    local p3 = car.paintCalls[#car.paintCalls][1].baseColor
    assertPaint(p3, render.pickPaint(102))
    tick(0.13)
    -- Speed spike (|dv| > 2.0 m/s) resets steadySince and must not learn on next 0.3s step.
    car.pos = vec3(25, 20, baseZ + learnedUp)
    car.speed = vec3(8, 0, 0)
    for _ = 1, 4 do tick(0.3) end
    car.pos = vec3(25, 20, baseZ - 1.0)
    car.speed = vec3(12, 0, 0) -- |dv| = 4 > 2.0 resets steadySince
    tick(0.3)
    tick(0.3) -- only 0.3s since spike
    rx.ghostTrafficRealState(7, { ghostId = 102, serverVID = "7-0", active = false, pose = fastRow })
    tick(0.01)
    rx.ghostTrafficRealState(7, { ghostId = 102, serverVID = "7-0", active = true, pose = fastRow, lease = 6 })
    tick(0.01)
    assert(math.abs((car.pos.z - baseZ) - learnedUp) < 1e-6, "learnPose resets steady window on speed spike (|dv| > 2.0)")
    tick(0.13)
    -- Invalid height measurement (> 2.0 m from road) also resets steadySince.
    car.pos = vec3(25, 20, baseZ + 5.0)
    car.speed = vec3(8, 0, 0)
    for _ = 1, 5 do tick(0.3) end
    car.pos = vec3(25, 20, baseZ - 1.0)
    tick(0.3) -- starts steadySince anew after invalid height
    tick(0.3) -- only 0.3s valid
    rx.ghostTrafficRealState(7, { ghostId = 102, serverVID = "7-0", active = false, pose = fastRow })
    tick(0.01)
    rx.ghostTrafficRealState(7, { ghostId = 102, serverVID = "7-0", active = true, pose = fastRow, lease = 7 })
    tick(0.01)
    assert(math.abs((car.pos.z - baseZ) - learnedUp) < 1e-6, "learnPose resets steady window on invalid height measurement")
    tick(0.13)
    -- Inactivity gap (1.5s with getActive()==false) resets steadySince.
    car.pos = vec3(25, 20, baseZ - 1.0)
    car.speed = vec3(8, 0, 0)
    tick(0.3) -- starts steadySince
    car:setActive(0)
    tick(1.5)
    car:setActive(1)
    tick(0.3) -- only 0.3s active since reactivation
    rx.ghostTrafficRealState(7, { ghostId = 102, serverVID = "7-0", active = false, pose = fastRow })
    tick(0.01)
    rx.ghostTrafficRealState(7, { ghostId = 102, serverVID = "7-0", active = true, pose = fastRow, lease = 8 })
    tick(0.01)
    assert(math.abs((car.pos.z - baseZ) - learnedUp) < 1e-6, "learnPose resets steady window while vehicle is inactive")
    tick(0.13)
    -- Drive steadily below road to verify lower clamp -0.35.
    car.pos = vec3(25, 20, baseZ - 1.0)
    car.speed = vec3(8, 0, 0)
    for _ = 1, 150 do tick(0.3) end
    rx.ghostTrafficRealState(7, { ghostId = 102, serverVID = "7-0", active = false, pose = fastRow })
    tick(0.01)
    rx.ghostTrafficRealState(7, { ghostId = 103, serverVID = "7-0", active = true, pose = fastRow, lease = 9 })
    tick(0.01)
    local learnedDown = car.pos.z - baseZ
    assert(learnedDown < -0.25 and learnedDown >= -0.35, "learnPose clamps negative hOff at -0.35 and restHeight keeps it")
    local p4 = car.paintCalls[#car.paintCalls][1].baseColor
    assertPaint(p4, render.pickPaint(103))

    -- 3. Hidden repair via onRealWorn on park() and via map.objects damage before promote.
    local paintCountBeforeRepair = #car.paintCalls
    local flexBefore = car.flexResets
    beamjoy_ghostTrafficPool.onRealWorn(301)
    car.resets = {}
    rx.ghostTrafficRealState(7, { ghostId = 103, serverVID = "7-0", active = false, pose = fastRow })
    assert(car.flexResets == flexBefore + 1 and car.resets[#car.resets] == RESET_ALL,
        "worn vehicle gets resetBrokenFlexMesh and RESET_ALL on park")
    assert(car.pos.z == -490 and car.speed.x == 0 and car:getActive() == true)
    tick(0.01)
    assert(car:getActive() == false and car.speed.x == 0, "repaired parked vehicle deactivates cleanly with zero speed")
    -- Paint cache cleared after RESET_ALL so next promote repaints even with same ghostId 103.
    rx.ghostTrafficRealState(7, { ghostId = 103, serverVID = "7-0", active = true, pose = fastRow, lease = 10 })
    tick(0.01)
    assert(#car.paintCalls == paintCountBeforeRepair + 1, "repair clears paint cache so next promote repaints")
    -- Damage via map.objects triggers hidden repair on park too.
    tick(0.13)
    car.resets = {}
    map.objects[301] = { damage = 55 }
    rx.ghostTrafficRealState(7, { ghostId = 103, serverVID = "7-0", active = false, pose = fastRow })
    assert(car.resets[#car.resets] == RESET_ALL, "map.objects damage > 30 triggers RESET_ALL on park")
    map.objects[301] = nil
    tick(0.01)
    -- Unworn vehicle still uses RESET_PHYSICS on park.
    rx.ghostTrafficRealState(7, { ghostId = 103, serverVID = "7-0", active = true, pose = fastRow, lease = 11 })
    tick(0.01)
    tick(0.13)
    car.resets = {}
    rx.ghostTrafficRealState(7, { ghostId = 103, serverVID = "7-0", active = false, pose = fastRow })
    assert(car.resets[#car.resets] == RESET_PHYSICS, "unworn vehicle keeps lightweight RESET_PHYSICS on park")
    tick(0.01)
    -- Damage via beamjoy_vehicles.vehicles[id].damages triggers repair on promoteOwner.
    beamjoy_vehicles.vehicles[301] = { isAi = true, damages = 80 }
    car.resets = {}
    rx.ghostTrafficRealState(7, { ghostId = 103, serverVID = "7-0", active = true, pose = fastRow, lease = 12 })
    tick(0.01)
    assert(car.resets[#car.resets] == RESET_ALL, "beamjoy_vehicles damage > 30 triggers RESET_ALL before promote")
    beamjoy_vehicles.vehicles[301] = nil

    -- 4. clear() cancels pending REV_CMD calls without leaking across sessions.
    tick(0.13)
    mark = #car.cmds + 1
    service.onClientEndMission()
    assert(car.deleted)
    local car2 = makePolishVehicle(301, vec3(25, 20, 10))
    service.onInit()
    rx.ghostTrafficState({ active = true, generation = 8, catalogConfirmed = true, catalog = stock })
    tick(1.5)
    assert(#car2.cmds == 0, "clear cancels pending revLater entries from previous generation")

    -- 5. Real VE Lua sandbox execution: lagging VE clock on 1.2s restore, recoverVisual with isSpawned=false, and clear().
    local function makeVeSandbox()
        local veClock = 100
        local origEmit = function() end
        local shiftLogic = { gearboxHandling = { arcadeAutoBrakeAVThreshold = 3 } }
        local env
        env = {
            math = math, type = type, pairs = pairs, ipairs = ipairs, string = string, tostring = tostring,
            rawget = rawget, rawset = rawset,
            os = { clockhp = function() return veClock end },
            particlefilter = { nodeCollision = origEmit },
            package = { loaded = { ["controller/shiftLogic-automaticGearbox"] = shiftLogic } },
            beamstate = { damage = 0 },
            physicsDt = 0.0005,
            wheels = { wheels = {} },
            v = { data = { nodes = {} } },
            powertrain = { getDevice = function() return nil end },
            ai = { setMode = function() end, setSpeedMode = function() end, setSpeed = function() end },
            obj = {
                getId = function() return 302 end,
                getDirectionVectorUp = function() return { cross = function() return { cross = function() return 0 end } end } end,
                getDirectionVector = function() return { x = 1, y = 0, z = 0 } end,
                queueGameEngineLua = function() end,
            },
        }
        env._G = env
        setmetatable(env, {
            __index = function(_, key) error("read of undeclared VE global " .. key) end,
            __newindex = function(_, key) error("write of undeclared VE global " .. key) end,
        })
        return {
            env = env,
            origEmit = origEmit,
            shiftLogic = shiftLogic,
            advance = function(dt) veClock = veClock + dt end,
            execAll = function(cmds, fromIdx, allowErrors)
                local errors = 0
                for i = fromIdx, #cmds do
                    local fn, err = loadstring(cmds[i])
                    assert(fn, "VE command failed to compile: " .. tostring(err))
                    setfenv(fn, env)
                    if allowErrors then
                        local ok = pcall(fn)
                        if not ok then errors = errors + 1 end
                    else
                        fn()
                    end
                end
                return errors
            end,
        }
    end

    -- 5a. Lagging VE clock (0.8s elapsed) + erroring setGearIndex inside REV_CMD MUST still restore VE state.
    rx.ghostTrafficPoolQuota(8, 1)
    tick(1)
    local car3 = objects[302]
    assert(car3)
    publishVehicle(302, "8-0")
    tick(0.1)
    tick(0.01)
    rx.ghostTrafficRealState(8, { serverVID = "8-0", active = false })
    rx.ghostTrafficRealState(8, { ghostId = 105, serverVID = "8-0", active = true, pose = fastRow, lease = 1 })
    tick(0.01)
    local sb = makeVeSandbox()
    sb.env.powertrain = {
        getDevice = function(name)
            if name == "mainEngine" then return { outputAV1 = 100, maxAV = 600, idleAV = 80 } end
            if name == "gearbox" then
                return {
                    outputAV1 = 100, gearIndex = 1, maxGearIndex = 3,
                    gearRatios = { 3.5, 2.0, 1.5 },
                    setGearIndex = function() error("simulated setGearIndex failure") end,
                }
            end
        end,
    }
    mark = #car3.cmds + 1
    tick(0.13)
    sb.execAll(car3.cmds, mark)
    assert(sb.env.particlefilter.nodeCollision ~= sb.origEmit, "QUIET_CMD wraps particlefilter.nodeCollision")
    assert(sb.shiftLogic.gearboxHandling.arcadeAutoBrakeAVThreshold == 0, "HOLD_OFF_CMD zeroes auto-brake threshold")
    assert(rawget(sb.env, "__bjGtHoldV") == 3, "HOLD_OFF_CMD saves the original threshold in the strict environment")
    mark = #car3.cmds + 1
    sb.advance(0.8) -- VE clock lags behind GE's 1.3s!
    tick(1.3)
    local revErrs = sb.execAll(car3.cmds, mark, true)
    assert(revErrs >= 1, "simulated setGearIndex error actually fired in VE sandbox")
    assert(sb.env.particlefilter.nodeCollision == sb.origEmit, "final step restores particlefilter.nodeCollision even if REV_CMD throws")
    assert(sb.env.particlefilter.gtEmit == nil and sb.env.particlefilter.gtQuiet == nil)
    assert(sb.shiftLogic.gearboxHandling.arcadeAutoBrakeAVThreshold == 3,
        "HOLD_ON_CMD restores auto-brake threshold even when VE clock lagged and REV_CMD threw")
    assert(rawget(sb.env, "__bjGtHoldV") == nil, "HOLD_ON_CMD clears the saved threshold")

    -- 5b. recoverVisual restores VE state immediately when records[serverVID].isSpawned == false.
    rx.ghostTrafficRealState(8, { ghostId = 105, serverVID = "8-0", active = false, pose = fastRow })
    tick(0.01)
    rx.ghostTrafficRealState(8, { ghostId = 105, serverVID = "8-0", active = true, pose = fastRow, lease = 2 })
    tick(0.01)
    mark = #car3.cmds + 1
    tick(0.13)
    sb.execAll(car3.cmds, mark)
    assert(sb.env.particlefilter.nodeCollision ~= sb.origEmit and sb.shiftLogic.gearboxHandling.arcadeAutoBrakeAVThreshold == 0)
    mark = #car3.cmds + 1
    records["8-0"].isSpawned = false
    tick(0.05) -- recoverVisual runs on live car3 even though isSpawned == false
    sb.execAll(car3.cmds, mark)
    assert(sb.env.particlefilter.nodeCollision == sb.origEmit, "recoverVisual restores particlefilter.nodeCollision")
    assert(sb.shiftLogic.gearboxHandling.arcadeAutoBrakeAVThreshold == 3, "recoverVisual restores auto-brake threshold")
    records["8-0"].isSpawned = true

    -- 6. Player takeover sends ghostTrafficPoolForget, restores VE state, and observers never deactivate player's car.
    rx.ghostTrafficRealState(8, { ghostId = 105, serverVID = "8-0", active = false, pose = fastRow })
    tick(0.01)
    rx.ghostTrafficRealState(8, { ghostId = 105, serverVID = "8-0", active = true, pose = fastRow, lease = 3 })
    tick(0.01)
    mark = #car3.cmds + 1
    tick(0.13)
    sb.execAll(car3.cmds, mark)
    assert(beamjoy_ghostTrafficPool.ownsLocal(302) == true and drivers[302] ~= nil)
    local takenRecord = { isAi = true }
    beamjoy_vehicles.vehicles[302] = takenRecord
    car3.playerUsable, car3.uiState = false, 0
    tx = {}
    be.getPlayerVehicleID = function(_, idx) return idx == 0 and 302 or -1 end
    mark = #car3.cmds + 1
    tick(0.05)
    sb.execAll(car3.cmds, mark)
    assert(sb.env.particlefilter.nodeCollision == sb.origEmit and sb.shiftLogic.gearboxHandling.arcadeAutoBrakeAVThreshold == 3,
        "player takeover restores VE state immediately")
    assert(beamjoy_ghostTrafficPool.ownsLocal(302) == false, "pool releases vehicle when player enters it")
    assert(drivers[302] == nil, "traffic driver removed when player takes over")
    assert(car3.alpha == 1 and car3.ai == 'ai.setMode("disabled")', "AI disabled and body visible on takeover")
    assert(takenRecord.isAi == false and car3.playerUsable == true and car3.uiState == 1,
        "taken vehicle is personal and usable through the normal UI")
    local forgetMsg = last("ghostTrafficPoolForget")
    assert(forgetMsg and forgetMsg[2] == 8 and forgetMsg[3] == 0,
        "owner sends ghostTrafficPoolForget(gen, vid) to server")
    -- Stale server demotion must NOT freeze or teleport the player's vehicle underground.
    car3.pos = vec3(50, 20, 10)
    rx.ghostTrafficRealState(8, { ghostId = 105, serverVID = "8-0", active = false, pose = fastRow })
    tick(0.05)
    assert(car3:getActive() == true and car3.pos.z == 10, "server demote does not park player-driven vehicle")
    assert(count("ghostTrafficPoolForget") == 1 and takenRecord.isAi == false
        and car3.playerUsable == true and car3.uiState == 1, "repeated takeover update preserves personal status")

    -- Observer side: receiving ghostTrafficPoolRemove(..., true) drops active/parked state without setActive(0).
    local remotePlayerCar = makePolishVehicle(405, vec3(55, 20, 10))
    publishVehicle(405, "9-2")
    rx.ghostTrafficRealState(8, { ghostId = 106, serverVID = "9-2", active = true, pose = fastRow, lease = 1 })
    tick(0.05)
    assert(remotePlayerCar:getActive() == true)
    rx.ghostTrafficPoolRemove(8, "9-2", 106, fastRow, true)
    tick(0.05)
    assert(remotePlayerCar:getActive() == true, "observer keeps player-driven car active on forgotten remove")
    rx.ghostTrafficRealState(8, { ghostId = 106, serverVID = "9-2", active = false, pose = fastRow })
    tick(0.05)
    assert(remotePlayerCar:getActive() == true, "observer ignores stale active=false after forgotten remove")

    -- Observer reused serverVID: a new remote vehicle object with same serverVID "9-2" works normally.
    remotePlayerCar:delete()
    local remoteReused = makePolishVehicle(406, vec3(55, 20, 10))
    publishVehicle(406, "9-2")
    rx.ghostTrafficRealState(8, { ghostId = 106, serverVID = "9-2", active = false, pose = fastRow })
    tick(0.05)
    assert(remoteReused:getActive() == false, "observer parks newly spawned vehicle reusing serverVID")
    rx.ghostTrafficRealState(8, { ghostId = 106, serverVID = "9-2", active = true, pose = fastRow, lease = 2 })
    tick(0.05)
    assert(remoteReused:getActive() == true, "observer wakes newly spawned vehicle reusing serverVID")

    -- Observer reverse order: stale active=false arrives BEFORE PoolRemove(..., true) -> wakes frozen car!
    local remoteFrozen = makePolishVehicle(407, vec3(55, 20, 10))
    publishVehicle(407, "9-3")
    rx.ghostTrafficRealState(8, { ghostId = 108, serverVID = "9-3", active = false, pose = fastRow })
    tick(0.05)
    assert(remoteFrozen:getActive() == false, "pre-condition: stale active=false deactivated remote car")
    rx.ghostTrafficPoolRemove(8, "9-3", 108, fastRow, true)
    tick(0.05)
    assert(remoteFrozen:getActive() == true, "forgotten remove wakes car frozen by earlier active=false")

    -- Observer reused serverVID with late be:getObjectByID materialization:
    -- old object deleted, new record.gameVehicleID assigned, active=false & active=true arrive before object spawns.
    local remoteOld = makePolishVehicle(410, vec3(55, 20, 10))
    publishVehicle(410, "9-4")
    rx.ghostTrafficRealState(8, { ghostId = 110, serverVID = "9-4", active = true, pose = fastRow, lease = 1 })
    tick(0.05)
    rx.ghostTrafficPoolRemove(8, "9-4", 110, fastRow, true)
    remoteOld:delete()
    records["9-4"] = { gameVehicleID = 411, isSpawned = true, serverVehicleString = "9-4", serverVehicleID = 4 }
    ids[411] = "9-4"
    -- objects[411] is still nil when server states arrive!
    rx.ghostTrafficRealState(8, { ghostId = 111, serverVID = "9-4", active = false, pose = fastRow })
    rx.ghostTrafficRealState(8, { ghostId = 111, serverVID = "9-4", active = true, pose = fastRow, lease = 2 })
    tick(0.05)
    -- Now the new vehicle materializes underground and inactive.
    local remoteLate = makePolishVehicle(411, vec3(25, 20, -490))
    remoteLate:setActive(0)
    tick(0.05)
    assert(remoteLate:getActive() == true and math.abs(remoteLate.pos.z - 10) < 1e-6,
        "reused serverVID with late be:getObjectByID materialization wakes and places new car on road")

    -- Observer deferred wake (> 10s, no blind timeout): active=false deactivates vehicle,
    -- PoolRemove(..., true, slotSeq) arrives while isSpawned=false, 15s pass, then isSpawned returns to true ->
    -- deferred wake restores setActive(1) on the same vehicle!
    local remoteDelayed = makePolishVehicle(412, vec3(55, 20, 10))
    publishVehicle(412, "9-5")
    rx.ghostTrafficRealState(8, { ghostId = 112, serverVID = "9-5", active = false, pose = fastRow, slotSeq = 20 })
    tick(0.05)
    assert(remoteDelayed:getActive() == false, "pre-condition: observer deactivated remote car")
    records["9-5"].isSpawned = false
    rx.ghostTrafficPoolRemove(8, "9-5", 112, fastRow, true, 20)
    tick(15)
    assert(remoteDelayed:getActive() == false, "still unstreamed while isSpawned==false after 15s")
    records["9-5"].isSpawned = true
    tick(0.05)
    assert(remoteDelayed:getActive() == true, "deferred wake activates same vehicle even after >10s delay")

    -- Temporary absence of both MPVehicleGE record and game object after Forget MUST NOT drop protection.
    local remoteTemp = makePolishVehicle(413, vec3(55, 20, 10))
    publishVehicle(413, "9-6")
    rx.ghostTrafficRealState(8, { ghostId = 113, serverVID = "9-6", active = true, pose = fastRow, lease = 1, slotSeq = 30 })
    tick(0.05)
    rx.ghostTrafficPoolRemove(8, "9-6", 113, fastRow, true, 30)
    local savedRec96, savedObj96 = records["9-6"], objects[413]
    records["9-6"], objects[413] = nil, nil
    -- Late stale active=false arrives while both record and object are temporarily nil.
    rx.ghostTrafficRealState(8, { ghostId = 113, serverVID = "9-6", active = false, pose = fastRow, slotSeq = 30 })
    rx.ghostTrafficRealState(8, { ghostId = 113, serverVID = "9-6", active = false, pose = fastRow })
    tick(0.05)
    -- Restore the exact same record and object -> must stay active!
    records["9-6"], objects[413] = savedRec96, savedObj96
    tick(0.05)
    assert(remoteTemp:getActive() == true, "temporary nil record/object after Forget does not drop stale-state protection")

    -- Reused serverVID with newer slotSeq while both record and object are still nil:
    -- newer active=false & active=true are accepted and activate the new vehicle once materialized.
    records["9-6"], objects[413] = nil, nil
    rx.ghostTrafficRealState(8, { ghostId = 114, serverVID = "9-6", active = false, pose = fastRow, slotSeq = 31 })
    rx.ghostTrafficRealState(8, { ghostId = 114, serverVID = "9-6", active = true, pose = fastRow, lease = 2, slotSeq = 31 })
    tick(0.05)
    local remoteNewSeq = makePolishVehicle(414, vec3(25, 20, -490))
    remoteNewSeq:setActive(0)
    publishVehicle(414, "9-6")
    tick(0.05)
    assert(remoteNewSeq:getActive() == true and math.abs(remoteNewSeq.pos.z - 10) < 1e-6,
        "newer slotSeq clears forget guard even when record/object were nil at packet arrival")

    -- Owner reused serverVID: replacement car spawned under same "8-0" registers, parks, and promotes cleanly.
    be.getPlayerVehicleID = nil
    rx.ghostTrafficPoolQuota(8, 1)
    tick(1)
    local reusedOwnerId = nextId
    local reusedOwner = objects[reusedOwnerId]
    assert(reusedOwner and reusedOwnerId ~= 302)
    tx = {}
    publishVehicle(reusedOwnerId, "8-0")
    tick(0.1)
    tick(0.01)
    local regMsg = last("ghostTrafficPoolRegister")
    assert(regMsg and regMsg[2] == 8 and regMsg[3] == 0, "replacement reusing serverVID registers cleanly")
    rx.ghostTrafficRealState(8, { serverVID = "8-0", active = false })
    assert(reusedOwner:getActive() == false and reusedOwner.pos.z == -490)
    rx.ghostTrafficRealState(8, { ghostId = 109, serverVID = "8-0", active = true, pose = fastRow, lease = 4 })
    tick(0.01)
    assert(reusedOwner.alpha == 0 and reusedOwner.pos.z == 10, "replacement reusing serverVID promotes cleanly")
    tick(0.13)
    assert(reusedOwner.alpha == 1 and reusedOwner:getActive() == true)

    -- Player enters pending vehicle when BeamMP record already exists but pending.serverVID is still nil.
    rx.ghostTrafficPoolQuota(8, 2)
    tick(1)
    local pendingId = nextId
    local pendingCar = objects[pendingId]
    assert(pendingCar and pendingId ~= reusedOwnerId)
    publishVehicle(pendingId, "8-5") -- BeamMP record exists before updateInventory assigns pending.serverVID
    tx = {}
    be.getPlayerVehicleID = function(_, idx) return idx == 0 and pendingId or -1 end
    tick(0.05)
    local pendingForget = last("ghostTrafficPoolForget")
    assert(pendingForget and pendingForget[2] == 8 and pendingForget[3] == 5,
        "player takeover in pending reads serverVID from MPVehicleGE and sends ghostTrafficPoolForget")
    assert(beamjoy_ghostTrafficPool.ownsLocal(pendingId) == false)
    assert(beamjoy_vehicles.forcedAiVids[pendingId] == nil,
        "taking a pending vehicle cancels its unconsumed pool AI override")
    be.getPlayerVehicleID = nil

    service.onClientEndMission()
    assert(not car3.deleted, "clear does not delete vehicle taken over by player")
    assert(not pendingCar.deleted, "clear does not delete player-entered pending vehicle")

    -- 5c. clear() restores VE state even if the vehicle was not actively driving (e.g. still parked/holding state).
    service.onInit()
    rx.ghostTrafficState({ active = true, generation = 9, catalogConfirmed = true, catalog = stock })
    rx.ghostTrafficPoolQuota(9, 1)
    be.getPlayerVehicleID = nil
    tick(1)
    local car4Id = nextId
    local car4 = objects[car4Id]
    assert(car4)
    publishVehicle(car4Id, "9-0")
    tick(0.1)
    tick(0.01)
    rx.ghostTrafficRealState(9, { serverVID = "9-0", active = false })
    rx.ghostTrafficRealState(9, { ghostId = 107, serverVID = "9-0", active = true, pose = fastRow, lease = 1 })
    tick(0.01)
    local sbClear = makeVeSandbox()
    mark = #car4.cmds + 1
    tick(0.13)
    sbClear.execAll(car4.cmds, mark)
    assert(sbClear.env.particlefilter.nodeCollision ~= sbClear.origEmit and sbClear.shiftLogic.gearboxHandling.arcadeAutoBrakeAVThreshold == 0)
    -- Clear via onClientEndMission immediately restores VE state.
    mark = #car4.cmds + 1
    service.onClientEndMission()
    sbClear.execAll(car4.cmds, mark)
    assert(sbClear.env.particlefilter.nodeCollision == sbClear.origEmit and sbClear.shiftLogic.gearboxHandling.arcadeAutoBrakeAVThreshold == 3,
        "clear() restores VE state immediately")
    service.onExtensionUnloaded()

    be.getPlayerVehicleID = nil
    spawn.spawnVehicle = savedSpawn
    map.objects = nil
    ColorF, createVehiclePaint, RESET_ALL = nil, nil, nil
end

-- Relevance by collision course and urgent promotion when the pool is exhausted.
do
    local savedBe, savedTx, savedRx = be, tx, rx
    local scene = {}
    local function sceneCar(id, x, y, speed)
        return {
            getActive = function() return true end,
            getID = function() return id end,
            getPosition = function() return vec3(x, y, 10) end,
            getDirectionVector = function() return vec3(1, 0, 0) end,
            getVelocity = function()
                return { x = speed, y = 0, z = 0, length = function() return math.abs(speed) end }
            end,
        }
    end
    local playerCar = sceneCar(1000, 0, 0, 20)
    local selectedCar = playerCar
    be = {
        getPlayerVehicle = function() return selectedCar end,
        getObjectCount = function() return #scene end,
        getObject = function(_, index) return scene[index + 1] end,
        getObjectByID = function() end,
    }
    local function newPool(free, ghosts)
        tx = {}
        local pool = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTrafficPool.lua")
        local nearby = {}
        for _, g in ipairs(ghosts) do
            nearby[#nearby + 1] = { id = g.id, distance = g.x * g.x + g.y * g.y,
                pose = { x = g.x, y = g.y, yaw = g.yaw or 90, speed = g.speed or 0 } }
        end
        pool.start(7, { nearby = function() return nearby end })
        pool.handlers().ghostTrafficPoolAvailability(7, free)
        scene = { playerCar }
        return pool, nearby
    end
    local function step(pool, ownVehicle) pool.update(0.4, vec3(0, 0, 10), nil, true, false, ownVehicle) end
    local function promotes()
        local list = {}
        for _, packet in ipairs(tx) do if packet[1] == "ghostTrafficPromote" then list[#list + 1] = packet end end
        return list
    end

    -- relevance(): the car ahead on the focus's line ranks before nearer cars beside it.
    local pool = newPool(1, {})
    local focus = { x = 0, y = 0, fx = 1, fy = 0, vx = 20, vy = 0 }
    local ahead = pool.relevance(focus, 12, 0, 12, 0, 0)
    local beside = pool.relevance(focus, 0, 5, 5, 0, 0)
    local behind = pool.relevance(focus, -40, 0, 40, 0, 0)
    assert(ahead == 12 - 20 * 3 and beside == 8 and behind == 70)
    assert(ahead < beside and beside < behind)
    assert(pool.relevance(focus, 12, 5, 13, 0, 0) == ahead, "the forward corridor includes lateral offsets up to 6 m")
    assert(pool.relevance(focus, 12, 0, 12, 20, 0) == 12, "no closing speed: plain along-track distance")
    assert(pool.relevance(focus, 30, 40, 50, 0, -30) < 45, "crossing ghost with TTC <= 2.5 s is urgent")
    assert(pool.relevance(focus, 30, 40, 50, 0, 30) >= 45, "a receding ghost at the same position is not urgent")

    -- scan(): picks the collision-course ghost, not the nearest one.
    pool = newPool(1, { { id = 1, x = 0, y = 5 }, { id = 2, x = 12, y = 0 } })
    step(pool)
    assert(#promotes() == 1 and promotes()[1][3] == 2 and promotes()[1][4] == true,
        "the ghost ahead on a collision course is promoted first and flagged urgent")

    pool = newPool(0, { { id = 1, x = 60, y = 0, yaw = 270, speed = 50 }, { id = 2, x = 12, y = 0 } })
    step(pool)
    assert(#promotes() == 1 and promotes()[1][3] == 2, "a closing ghost at the bumper outranks a farther one")

    -- Exhausted pool: urgent ghost ignores the 16 m rule, still never overlaps a car body.
    pool = newPool(0, { { id = 3, x = 10, y = 0 } })
    scene = { playerCar, sceneCar(1001, 0, 0, 0) }
    step(pool)
    assert(#promotes() == 1 and promotes()[1][3] == 3 and promotes()[1][4] == true,
        "urgent promote is sent with no free slots and ignores the 16 m radius")
    step(pool); step(pool)
    assert(#promotes() == 1, "interval and per-ghost cooldown prevent repeated urgent requests")

    pool = newPool(0, { { id = 4, x = 3.5, y = 0 } })
    step(pool)
    assert(#promotes() == 0, "urgent promotion refuses a ghost overlapping a real car body at 3.5 m")
    pool = newPool(0, { { id = 4, x = 4.5, y = 0 } })
    step(pool)
    assert(#promotes() == 1 and promotes()[1][4] == true, "urgent promotion allows the almost-touching ghost at 4.5 m")

    local nearby
    pool, nearby = newPool(1, { { id = 7, x = -40, y = 0 } })
    local function scanAfter(dt) pool.update(dt, vec3(0, 0, 10), nil, true, false, playerCar) end
    scanAfter(0)
    assert(#promotes() == 1 and promotes()[1][4] == false)
    nearby[2] = { id = 8, distance = 144, pose = { x = 12, y = 0, yaw = 90 } }
    scanAfter(0.15)
    assert(#promotes() == 2 and promotes()[2][3] == 8 and promotes()[2][4] == true,
        "the next scan can promote an urgent ghost while the ordinary interval is still active")
    nearby[3] = { id = 9, distance = 169, pose = { x = 13, y = 0, yaw = 90 } }
    scanAfter(0.125)
    assert(#promotes() == 2)
    scanAfter(0.125)
    assert(#promotes() == 3 and promotes()[3][3] == 9 and promotes()[3][4] == true,
        "another urgent request can be sent after 0.25 s")
    nearby[1].distance, nearby[1].pose.x = 100, 10
    scanAfter(1.125)
    assert(promotes()[4][3] == 7 and promotes()[4][4] == true,
        "a previously ordinary request can be retried urgently after 1.5 s")

    -- Non-urgent ghost with no free slot sends nothing; with a free slot it is flagged false.
    pool = newPool(0, { { id = 5, x = -40, y = 0 } })
    step(pool)
    assert(#promotes() == 0, "non-urgent ghost never requests a promotion when the pool is exhausted")
    pool = newPool(1, { { id = 5, x = -40, y = 0 } })
    step(pool)
    assert(#promotes() == 1 and promotes()[1][4] == false)
    -- Non-urgent ghosts still keep the 16 m spacing.
    pool = newPool(1, { { id = 6, x = -40, y = 0 } })
    scene = { playerCar, sceneCar(1002, -30, 0, 10) }
    step(pool)
    assert(#promotes() == 0, "non-urgent ghost keeps the 16 m spacing")

    selectedCar = sceneCar(1003, 900, 900, -20)
    selectedCar.getDirectionVector = function() return vec3(-1, 0, 0) end
    local aiCar = sceneCar(1004, 300, 300, 0)
    aiCar.jbeam = "simple_traffic"
    playerCar.jbeam = "unicycle"
    local savedGetByGameID, savedGetVehicles = extensions.MPVehicleGE.getVehicleByGameID,
        extensions.MPVehicleGE.getVehicles
    local savedRegistry = beamjoy_vehicles.vehicles
    local mpRecords = {
        { gameVehicleID = 1003, isLocal = false },
        { gameVehicleID = 1004, isLocal = true },
        { gameVehicleID = 1005, isLocal = true },
        { gameVehicleID = 1000, isLocal = true },
    }
    local localObjects = { [1000] = playerCar, [1003] = selectedCar, [1004] = aiCar }
    be.getObjectByID = function(_, id) return localObjects[id] end
    extensions.MPVehicleGE.getVehicles = function() return mpRecords end
    extensions.MPVehicleGE.getVehicleByGameID = function(id)
        for _, record in ipairs(mpRecords) do
            if record.gameVehicleID == id then return record end
        end
    end
    beamjoy_vehicles.vehicles = { [1004] = { isAi = true } }
    local targets = { { id = 1, x = 0, y = 6 }, { id = 2, x = 12, y = 0 }, { id = 3, x = -40, y = 0 } }
    pool = newPool(1, targets)
    step(pool, playerCar)
    assert(#promotes() == 1 and promotes()[1][3] == 2,
        "pool ranks ghosts using the supplied own vehicle's direction and speed while spectating")
    assert(pool.getOwnPlayerVehicle() == playerCar, "remote, AI and missing cars are skipped; own unicycle counts")
    pool = newPool(1, targets)
    step(pool)
    assert(#promotes() == 1 and promotes()[1][3] == 1,
        "without an explicit own vehicle, pool ignores the spectated vehicle's motion")
    local mp = extensions.MPVehicleGE
    extensions.MPVehicleGE = nil
    assert(pool.getOwnPlayerVehicle() == selectedCar, "without BeamMP the current vehicle is the fallback")
    extensions.MPVehicleGE = mp
    extensions.MPVehicleGE.getVehicleByGameID, extensions.MPVehicleGE.getVehicles = savedGetByGameID, savedGetVehicles
    beamjoy_vehicles.vehicles = savedRegistry
    be, tx, rx = savedBe, savedTx, savedRx
end

do
    local pool = beamjoy_ghostTrafficPool
    local typed = { stock[1], { model = "custom_fleet", config = "family/van", weight = 30 },
        { model = "custom_fleet", config = "missing", weight = 30 } }
    local started, configPaths = {}, {}
    jsonReadFile = function(path)
        configPaths[#configPaths + 1] = path
        if path:match("/missing%.pc$") then return nil end
        return { parts = {} }
    end
    spawn.spawnVehicle = function(model, config, pos)
        assert(type(config.parts) == "table" and type(config.beamjoyGhostTrafficSpawn) == "string")
        local index = #started + 1
        local v = makeVehicle(2000 + index, pos)
        local height = model == "custom_fleet" and 0.70 or 0.22
        v.initialNodePosBB = { minExtents = { z = 0 } }
        v.getInitialNodePosition = function() return { z = height } end
        started[index] = { model = model, v = v }
        return v
    end
    service.onInit()
    rx.ghostTrafficState({ active = true, generation = 10, catalog = stock, catalogConfirmed = false })
    rx.ghostTrafficPoolQuota(10, 2)
    tick(1)
    assert(#started == 0, "pool waits for server confirmation")
    rx.ghostTrafficCatalog(10, typed)
    for index = 1, 2 do
        tick(1)
        local car = started[index].v
        local serverVID = "10-" .. index
        publishVehicle(car.id, serverVID)
        assert(beamjoy_vehicles.forcedAiVids[car.id], "models are marked AI as soon as they spawn")
        tick(0.1); tick(0.01)
        local reg = last("ghostTrafficPoolRegister")
        assert(reg[2] == 10 and reg[3] == index and reg[4] == index)
        rx.ghostTrafficRealState(10, { serverVID = serverVID, active = false })
        rx.ghostTrafficRealState(10, { serverVID = serverVID, active = true, ghostId = 80 + index,
            pose = { 80 + index, (index * 20 + 20) * 10, 200, 90, 0, index }, lease = index })
        tick(0.01)
    end
    assert(started[1].model == "simple_traffic" and started[2].model == "custom_fleet")
    assert(configPaths[1] == "/vehicles/simple_traffic/vivace_base.pc" and configPaths[2] == "/vehicles/custom_fleet/family/van.pc")
    assert(math.abs(started[1].v.pos.z - 10.22) < 1e-6 and math.abs(started[2].v.pos.z - 10.70) < 1e-6)
    rx.ghostTrafficPoolQuota(10, 3)
    tick(1)
    assert(#started == 2 and configPaths[3]:match("/missing%.pc$"))
    tick(1)
    assert(#started == 3 and started[3].model == "simple_traffic", "a missing config does not block filling the pool")
    rx.ghostTrafficState({ active = true, generation = 11, reset = true, catalog = stock, catalogConfirmed = false })
    assert(started[1].v.deleted and started[2].v.deleted and started[3].v.deleted and not pool.ownsLocal(started[2].v.id))

    local retryCatalog = { typed[1], typed[2] }
    rx.ghostTrafficState({ active = true, generation = 12, reset = true, catalog = retryCatalog, catalogConfirmed = true })
    assert(rx.ghostTrafficPoolDenied, "the client handles server spawn denials")
    rx.ghostTrafficPoolQuota(12, 2)
    tick(1)
    assert(#started == 4)
    local function expectRetryAfter(seconds)
        local before = #started
        tick(seconds - 1)
        assert(#started == before, "backoff holds across all configs")
        tick(1)
        assert(#started == before + 1, "the next attempt starts after the backoff")
    end

    rx.ghostTrafficPoolDenied(12)
    expectRetryAfter(5)
    assert(started[4].v.deleted and started[5].model ~= started[4].model)
    rx.ghostTrafficPoolDenied(12)
    rx.ghostTrafficPoolQuota(12, 0)
    tick(1)
    rx.ghostTrafficPoolQuota(12, 2)
    expectRetryAfter(9)

    local unregistered = started[6].v
    publishVehicle(unregistered.id, "12-1")
    tick(0); tick(0)
    local registrations = count("ghostTrafficPoolRegister")
    assert(last("ghostTrafficPoolRegister")[2] == 12 and last("ghostTrafficPoolRegister")[3] == 1)
    tick(19)
    assert(count("ghostTrafficPoolRegister") == registrations + 1 and #started == 6)
    tick(1)
    assert(unregistered.deleted and count("ghostTrafficPoolRegister") == registrations + 1)
    expectRetryAfter(20)
    assert(count("ghostTrafficPoolRegister") == registrations + 1, "timed-out slot no longer registers")

    rx.ghostTrafficPoolDenied(12)
    expectRetryAfter(30)
    rx.ghostTrafficPoolDenied(12)
    expectRetryAfter(30)
    local accepted = started[9].v
    publishVehicle(accepted.id, "12-2")
    rx.ghostTrafficPoolDenied(11)
    tick(0); tick(0)
    assert(last("ghostTrafficPoolRegister")[3] == 2 and not accepted.deleted)
    rx.ghostTrafficRealState(12, { serverVID = "12-2", active = false })
    tick(1); tick(0)
    assert(#started == 10)
    rx.ghostTrafficPoolDenied(12)
    expectRetryAfter(5)

    rx.ghostTrafficPoolDenied(12)
    rx.ghostTrafficState({ active = true, generation = 13, reset = true, catalog = retryCatalog, catalogConfirmed = true })
    rx.ghostTrafficPoolQuota(13, 1)
    tick(1)
    assert(#started == 12, "clearing the pool discards the previous spawn deadline")
    rx.ghostTrafficPoolDenied(13)
    expectRetryAfter(5)
    service.onExtensionUnloaded()
end

do
    local firstID = 4000
    local slotCount = 11
    local spawnedModels = {}
    spawn.spawnVehicle = function(model, _, pos)
        spawnedModels[#spawnedModels + 1] = model
        return makeVehicle(firstID + #spawnedModels, pos)
    end
    service.onInit()
    rx.ghostTrafficState({ active = true, generation = 14, catalogConfirmed = true, catalog = {
        stock[1], { model = "custom_fleet", config = "compact", weight = 10 },
    } })
    rx.ghostTrafficPoolQuota(14, slotCount)
    for index = 1, slotCount do
        tick(1)
        local serverVID = "14-" .. index
        assert(#spawnedModels == index)
        publishVehicle(firstID + index, serverVID)
        tick(0); tick(0)
        assert(last("ghostTrafficPoolRegister")[3] == index)
        rx.ghostTrafficRealState(14, { serverVID = serverVID, active = false })
        tick(0)
    end
    local rareCount = 0
    for _, model in ipairs(spawnedModels) do
        if model == "custom_fleet" then rareCount = rareCount + 1 end
    end
    assert(rareCount == 1 and spawnedModels[1] == "simple_traffic" and spawnedModels[2] == "custom_fleet",
        "weights 100 and 10 produce ten common cars and one rare car, with rotation breaking ties")
    service.onExtensionUnloaded()
end
do
    local pool, gen, id, serverVID = beamjoy_ghostTrafficPool, 15, 4500, "15-1"
    local focus = vec3(5, 20, 10)
    local shell, playerID
    local function step(dt, canSpawn)
        pool.update(dt, focus, nil, true, canSpawn)
    end
    be.getPlayerVehicleID = function() return playerID or -1 end
    spawn.spawnVehicle = function(_, _, pos) return makeVehicle(id, pos) end
    assert(roads.build())
    pool.start(gen, {
        nearby = function() return {} end,
        hideGhost = function() shell = nil end, showGhost = function() shell = nil end,
        setShell = function(_, x) shell = x end,
    })
    local handlers = pool.handlers()
    handlers.ghostTrafficPoolQuota(gen, 1)
    local function register(seq)
        step(1, true)
        publishVehicle(id, serverVID)
        step(0.1)
        step(0.01)
        handlers.ghostTrafficRealState(gen, { serverVID = serverVID, active = false, slotSeq = seq })
        return objects[id]
    end
    local function promote(lease)
        handlers.ghostTrafficRealState(gen, { serverVID = serverVID, active = true, slotSeq = 51,
            ghostId = lease, lease = lease, pose = { lease, 250, 200, 90, 80, 1 } })
        step(0.01)
    end

    local car = register(51)
    promote(1)
    assert(car.alpha == 0)
    local position, direction, velocity = car.getPosition, car.getDirectionVector, car.getVelocity
    local positionReads = 0
    car.getPosition = function(self)
        positionReads = positionReads + 1
        if positionReads ~= 2 then return position(self) end
    end
    step(0.2)
    car.getPosition = position
    assert(car.alpha == 1 and not shell and car.speed.x > 0 and last("ghostTrafficPromoteAck")[3] == 1,
        "the verified position is used for both launch and reveal")

    local demotes = count("ghostTrafficDemote")
    car.pos.x = focus.x + 250
    car.getPosition = function() end
    step(0.2)
    car.getPosition = position
    car.getDirectionVector = function() end
    step(0.2)
    assert(count("ghostTrafficDemote") == demotes, "scan skips missing position or direction")
    car.getDirectionVector, car.getVelocity = direction, function() end
    step(0.2)
    assert(count("ghostTrafficDemote") == demotes + 1 and last("ghostTrafficDemote")[7] == 0)
    car.getVelocity = velocity

    handlers.ghostTrafficRealState(gen, { serverVID = serverVID, active = false, slotSeq = 51 })
    step(0.2)
    promote(2)
    assert(car.alpha == 0 and shell)
    car.getPosition = function() end
    step(1.5)
    assert(car.alpha == 0, "promotion can still settle before its deadline")
    step(0.2)
    assert(car.alpha == 1 and not shell, "timeout restores the mesh and removes the shell")
    car.getPosition = position
    step(0.2)
    assert(car.alpha == 1 and last("ghostTrafficPromoteAck")[3] == 1, "timed-out lease does not hide the car again")

    playerID = id
    step(0.1)
    assert(not pool.ownsLocal(id))
    playerID = nil
    local replacement = register(52)
    assert(replacement ~= car and pool.ownsLocal(id))
    handlers.ghostTrafficPoolRemove(gen, serverVID, nil, nil, true, 51)
    assert(pool.ownsLocal(id), "late removal leaves a replacement slot owned")
    local forgets = count("ghostTrafficPoolForget")
    playerID = id
    step(0.1)
    assert(not pool.ownsLocal(id) and count("ghostTrafficPoolForget") == forgets + 1,
        "a different vehicle reusing the local ID can be taken over")
    playerID = nil
    register(53)
    handlers.ghostTrafficPoolRemove(gen, serverVID, nil, nil, true, 53)
    assert(not pool.ownsLocal(id), "removal of the current slot clears ownership")
    pool.clear()
end
do
    local pool, gen = beamjoy_ghostTrafficPool, 19
    local focus = vec3(5, 20, 10)
    local serverVID, id, ghostId = "19-1", 4900, 100
    local handlers = pool.handlers()
    local function row(x) return { ghostId, x * 10, 200, 90, 200, 1 } end
    local function ground(x) return 10 + 0.15 * x end
    local savedNodes = nodes
    nodes = {
        a = { pos = vec3(-100, 20, ground(-100)), radius = 4, links = { b = { inNode = "a" } } },
        b = { pos = vec3(600, 20, ground(600)), radius = 4, links = {} },
    }
    assert(roads.build())
    spawn.spawnVehicle = function(_, _, pos) return makeVehicle(id, pos) end

    local function step(dt, canSpawn)
        pool.update(dt, focus, nil, true, canSpawn)
        render.update(dt, focus, "traffic.dae")
    end

    local function start()
        objects, records, ids, drivers, statics, tx = {}, {}, {}, {}, {}, {}
        pool.start(gen, render)
    end

    local function lease(seq, active)
        handlers.ghostTrafficRealState(gen, { ghostId = ghostId, serverVID = serverVID,
            active = active, lease = seq, pose = row(40), slotSeq = 51 })
    end

    local function drawLeadIn(dt)
        render.receive({ row(36) })
        step(0.2)
        render.receive({ row(40) })
        for _ = 1, math.ceil(0.05 / dt) do step(dt) end
        assert(#statics == 1 and not statics[1].hidden and statics[1].pos.x < 39)
        return statics[1].pos
    end

    local function visible(car)
        local real = car.alpha == 1 and car:getActive()
        local ghost = not statics[1].hidden
        assert(real ~= ghost and #statics == 1, "each frame shows exactly one car")
        if ghost then return statics[1].pos end
        return vec3(car.pos.x, car.pos.y, car.pos.z - 0.4)
    end

    local function checkStep(previous, current, dt)
        local dx = current.x - previous.x
        assert(dx > 0 and math.abs(dx - 20 * dt) <= 0.5, "handoff keeps moving within the XY step budget")
        assert(math.abs(current.y - previous.y) < 1e-6 and math.abs(current.z - previous.z) <= 0.150001,
            "handoff follows the road without a height jump")
    end

    for _, fps in ipairs({ 40, 50, 60, 70 }) do
        local dt = 1 / fps
        start()
        handlers.ghostTrafficPoolQuota(gen, 1)
        step(1, true)
        local car = objects[id]
        publishVehicle(id, serverVID)
        step(dt)
        step(dt)
        handlers.ghostTrafficRealState(gen, { serverVID = serverVID, active = false, slotSeq = 51 })
        car.initialNodePosBB = { minExtents = vec3(0, 0, -0.35) }
        car.getInitialNodePosition = function() return vec3(0, 0, 0.05) end
        local previous = drawLeadIn(dt)
        local placement, setPosition = nil, car.setPositionRotation
        car.setPositionRotation = function(_, ...) placement = { ... } end
        lease(1, true)
        local launchFrame = math.ceil(0.12 / dt)
        for frame = 0, launchFrame do
            if frame == launchFrame then
                car.setPositionRotation = setPosition
                car:setPositionRotation(unpack(placement))
            end
            step(dt)
            local current = visible(car)
            checkStep(previous, current, dt)
            if frame * dt < 0.12 then
                assert(car.alpha == 0 and car.speed.x == 0 and car.pos.z < -200,
                    "the shell moves while the owner transform is pending")
            end
            previous = current
        end
        assert(car.alpha == 1 and math.abs(car.pos.z - ground(car.pos.x) - 0.4) < 0.01)
        assert(car.speed.x > 19 and car.speed.z > 2 and count("ghostTrafficPromoteAck") == 1)
        pool.clear()
        render.reset()

        for _, early in ipairs({ true, false }) do
            start()
            car = makeVehicle(id, vec3(25, 20, -490))
            car.initialNodePosBB = { minExtents = vec3(0, 0, -0.35) }
            car.getInitialNodePosition = function() return vec3(0, 0, 0.05) end
            publishVehicle(id, serverVID)
            lease(1, false)
            previous = drawLeadIn(dt)
            local receivedAt = early and 1 or math.ceil(0.19 / dt)
            local function receiveTransform(x)
                car.pos = vec3(x, 20, ground(x) + 0.4)
                car.speed = vec3(20, 0, 3)
            end
            if early then
                car:setActive(1)
                receiveTransform(previous.x + 20 * dt)
            end
            trace = {}
            lease(2, true)
            local drivingBefore = inserted
            for frame = 1, receivedAt + 2 do
                if (early and frame > 1) or (not early and frame >= receivedAt) then
                    receiveTransform(previous.x + 20 * dt)
                end
                step(dt)
                local current = visible(car)
                checkStep(previous, current, dt)
                assert(car.alpha == (frame <= math.max(1, receivedAt - 1) and 0 or 1))
                previous = current
            end
            local placements = 0
            for _, event in ipairs(trace) do if event == "teleport" then placements = placements + 1 end end
            assert(placements == (early and 0 or 1), "observer preserves an early transform and places a deep car only once")
            assert(car.ai == nil and inserted == drivingBefore and count("ghostTrafficPromoteAck") == 0)

            lease(2, false)
            step(dt)
            assert(car.alpha == 1 and not car:getActive() and not statics[1].hidden)
            car.pos = vec3(0, 0, 0)
            lease(3, true)
            step(dt)
            assert(car.alpha == 0 and not statics[1].hidden)
            for _ = 1, math.ceil(0.25 / dt) + 1 do step(dt) end
            assert(car.alpha == 1 and render.getHandoffPose(ghostId), "invalid transform restores the ghost and releases alpha")
            lease(3, false)
            step(dt)
            receiveTransform(statics[1].pos.x + 20 * dt)
            lease(4, true)
            step(dt)
            assert(car.alpha == 0 and not statics[1].hidden)
            handlers.ghostTrafficPoolRemove(gen, serverVID, ghostId, row(40), true, 51)
            assert(car.alpha == 1 and car:getActive(), "forgotten slot releases a hidden vehicle")
            pool.clear()
            render.reset()
        end

        for _, offset in ipairs({ 2.2, -2.0 }) do
            start()
            car = makeVehicle(id, vec3(40, 20, ground(40) + 0.4))
            car.initialNodePosBB = { minExtents = vec3(0, 0, -0.35) }
            car.getInitialNodePosition = function() return vec3(0, 0, 0.05) end
            publishVehicle(id, serverVID)
            drawLeadIn(dt)
            lease(1, true)
            step(dt)
            assert(car.alpha == 0)
            local first = visible(car)
            previous = first
            local corrected = false
            for frame = 1, math.ceil(0.25 / dt) + 1 do
                local predictedX = first.x + 20 * frame * dt
                local networkX = predictedX + offset
                car.pos = vec3(networkX, 20, ground(networkX) + 0.4)
                car.speed = vec3(20, 0, 3)
                step(dt)
                local current = visible(car)
                assert(current.x >= previous.x - 0.25 and math.abs(current.z - previous.z) <= 0.3,
                    "observer catch-up and reveal stay within the step limits")
                if car.alpha == 0 then
                    corrected = corrected or (current.x - predictedX) * offset > 0
                    local climb = ground(current.x) - ground(first.x)
                    assert(math.abs(current.z - first.z - climb) < 0.01,
                        "observer shell climbs with its corrected horizontal position")
                end
                previous = current
            end
            assert(corrected and car.alpha == 1, "the shell corrects its trajectory and hands off to the remote car")
            pool.clear()
            render.reset()
        end
    end
    nodes = savedNodes
    assert(roads.build())
end
do
    local pool, gen, id, serverVID = beamjoy_ghostTrafficPool, 20, 5000, "20-1"
    local car = makeVehicle(id, vec3(50, 20, 10))
    publishVehicle(id, serverVID)
    pool.start(gen, { hideGhost = function() end, showGhost = function() end })
    local onRealState = pool.handlers().ghostTrafficRealState
    local function applyState(active, slotSeq, lease)
        onRealState(gen, { serverVID = serverVID, active = active, slotSeq = slotSeq, lease = lease,
            ghostId = 120, pose = { 120, 500, 200, 90, 80, 1 } })
        pool.update(0.01)
    end

    applyState(false, 51)
    applyState(true, 51, 2)
    assert(car:getActive(), "the current lease wakes the vehicle")
    applyState(false, 51, 1)
    assert(car:getActive(), "a release with an older lease cannot park an active vehicle")
    applyState(false, nil, 1)
    assert(car:getActive(), "a release without slotSeq still checks the lease")
    applyState(false, 50, 3)
    assert(car:getActive(), "a release from an older slot cannot park an active vehicle")

    applyState(false, 51, 2)
    assert(not car:getActive(), "a release with the current lease parks the vehicle")
    applyState(true, 50, 3)
    assert(not car:getActive(), "a promotion from an older slot cannot wake a parked vehicle")
    applyState(true, 51, 1)
    assert(not car:getActive(), "an older lease cannot wake a parked vehicle after release")

    applyState(true, 52, 1)
    assert(car:getActive(), "a new slot accepts a lease below the previous slot's lease")
    pool.clear()
end
do
    local pool, gen = beamjoy_ghostTrafficPool, 21
    local focus = vec3(5, 20, 10)
    local spawned = {}
    spawn.spawnVehicle = function(_, _, pos)
        local car = makeVehicle(5100 + #spawned, pos)
        spawned[#spawned + 1] = car
        return car
    end
    pool.start(gen, {})
    pool.setCatalog(stock)
    local handlers = pool.handlers()
    handlers.ghostTrafficPoolQuota(gen, 2)
    pool.update(1, focus, nil, false, true)
    local parked = assert(spawned[1])
    publishVehicle(parked.id, "21-1")
    pool.update(0.1, nil, nil, false, true)
    pool.update(0.1, nil, nil, false, true)
    local registration = last("ghostTrafficPoolRegister")
    assert(registration and registration[2] == gen and registration[3] == 1 and not parked:getActive(),
        "a pending vehicle can finish parking and register without a focus")
    assert(pool.getStatus(nil, true) == nil, "a viewer without a focus has no pool loading spinner")
    handlers.ghostTrafficRealState(gen, { serverVID = "21-1", active = false, slotSeq = 1 })
    pool.update(1, nil, nil, false, true)
    assert(#spawned == 1, "available quota cannot spawn a vehicle without a focus")

    pool.update(1, focus, nil, false, true)
    local pending = assert(spawned[2])
    handlers.ghostTrafficPoolQuota(gen, 0)
    pool.update(1, nil, nil, false, true)
    assert(parked.deleted and pending.deleted and #spawned == 2
        and not pool.ownsLocal(parked.id) and not pool.ownsLocal(pending.id),
        "zero quota deletes idle owned vehicles and cancels unregistered spawns without a focus")
    pool.clear()
end
do
    local pool, gen, id, serverVID = beamjoy_ghostTrafficPool, 22, 5200, "22-1"
    local focus = vec3(0, 20, 10)
    local ghostId = 100
    local row = { ghostId, 950, 200, 90, 0, 1 }
    local car = makeVehicle(id, vec3(95, 20, 10))
    publishVehicle(id, serverVID)
    local owner = { ping = -1 }
    records[serverVID].getOwner = function() return owner end
    ColorF = function(r, g, b, a)
        return { asLinear4F = function() return { r, g, b, a } end }
    end
    local paints = 0
    local function applyPaint(_, layers)
        paints = paints + 1
        local rgb = layers[1].baseColor
        assertPaint(rgb, statics[1].instanceColor)
    end
    car.setMetallicPaintData = applyPaint
    car.speed = vec3(0, 0, 0)
    statics = {}
    render.reset()
    pool.start(gen, render)
    local onRealState = pool.handlers().ghostTrafficRealState
    local function lease(active, seq)
        onRealState(gen, { serverVID = serverVID, ghostId = ghostId, active = active, pose = row, lease = seq })
    end
    local function step(dt)
        roads.beginFrame()
        pool.update(dt)
        render.update(dt, focus, "traffic.dae")
    end
    render.receive({ row })
    step(0)
    lease(true, 1)
    step(0.01)
    assert(paints == 1 and car.alpha == 0, "observer paints once before revealing the car at 95 m")
    local baseline = statics[1].pos
    trace = {}
    car.pos = vec3(115, 20, 14)
    step(0.24)
    assert(car.alpha == 0 and statics[1].pos.x == baseline.x)
    render.receive({ row }) -- The server keeps sending the pre-promotion position.
    step(0.02)
    local fallback = statics[1].pos
    assert(car.alpha == 0 and car.pos.x == 115 and car.pos.z == 14 and #trace == 0
        and fallback.x > baseline.x and fallback.x - baseline.x <= 0.160001
        and fallback.z > baseline.z and fallback.z - baseline.z <= 0.060001,
        "a mismatch starts a short, bounded shell correction without moving the remote physics")
    render.receive({ row })
    step(0.23)
    assert(car.alpha == 0 and render.getPose(ghostId).x == 95, "the server track stays locked throughout the grace period")
    step(0.02)
    assert(car.alpha == 1 and statics[1].hidden and car.pos.x == 115 and car.pos.z == 14
        and #trace == 1 and trace[1] == "show" and paints == 1,
        "the observer reveals at the final deadline even when the real car still disagrees with the locked track")

    lease(false, 1)
    car.pos = vec3(0, 0, 0) -- Network transform not yet available at wake.
    render.receive({ row })
    lease(true, 2)
    step(0.01)
    assert(car.alpha == 0)
    step(0.26)
    assert(car.alpha == 1 and render.getHandoffPose(ghostId), "an unresolved pose releases the shell and restores alpha")
    trace = {}
    car.pos = vec3(115, 20, 14)
    step(0.01)
    assert(car.alpha == 1 and statics[1].hidden and car.pos.x == 115 and car.pos.z == 14
        and #trace == 1 and trace[1] == "show",
        "a late mismatched network pose stays visible after the handoff was cleared")

    row[5] = 200
    owner.ping = 50
    lease(false, 2)
    assert(math.abs(render.getPose(ghostId).x - 96) < 1e-6, "observer demotion converts reported ping from milliseconds")
    owner.ping = 800
    lease(false, 2)
    assert(math.abs(render.getPose(ghostId).x - 101) < 1e-6, "observer demotion caps ping lead at 300 ms")
    owner.ping = -1
    lease(false, 2)
    assert(math.abs(render.getPose(ghostId).x - 95) < 1e-6, "unknown ping adds no lead")

    lease(true, 3)
    step(0.01)
    assert(paints == 1, "the same observer object and palette reuse the paint across leases")
    car = makeVehicle(id, vec3(95, 20, 10))
    car.setMetallicPaintData = applyPaint
    step(0.01)
    assert(paints == 2, "an observer object recreated with the same ID gets its own paint")
    ColorF = nil
    pool.clear()
    render.reset()
end
io.open = originalOpen
print("ghost traffic pool client regression PASS")
