-- SPDX-License-Identifier: GPL-3.0-only
package.path = "BeamJoyClient/lua/?.lua;" .. package.path
local base = "ge/extensions/beamjoy/ghostTraffic"
local roads, sim, render = require(base .. "Roads"), require(base .. "Sim"), require(base .. "Render")
local rx, tx, objects, records, ids, trace = {}, {}, {}, {}, {}, {}
local spawns, marks, ghostHides, ghostShows, inserted, removed = 0, 0, 0, 0, 0, 0
local player
RESET_PHYSICS = 7

vec3 = function(x, y, z) return { x = x, y = y, z = z } end
quat = function(x, y, z, w) return { x = x, y = y, z = z, w = w } end
quatFromDir = function() return quat(0, 0, 0, 1) end
getCameraPosition = function() return player end
castRayStatic = function() return 3 end
local nodes = {
    a = { pos = vec3(-100, 20, 10), radius = 4, links = { b = { inNode = "a" } } },
    b = { pos = vec3(600, 20, 10), radius = 4, links = {} },
}
map = { getMap = function() return { nodes = nodes } end, request = function() end }
local sceneVehicles = {}
be = {
    getObjectByID = function(_, id) return objects[id] end,
    getPlayerVehicle = function() return player and { getPosition = function() return player end } end,
    getObjectsCount = function()
        sceneVehicles = {}
        for _, veh in pairs(objects) do sceneVehicles[#sceneVehicles + 1] = veh end
        if player then
            sceneVehicles[#sceneVehicles + 1] = {
                active = 1,
                getID = function() return -1 end,
                getPosition = function() return player end,
                getDirectionVector = function() return vec3(1, 0, 0) end,
                getVelocity = function() return { length = function() return 0 end } end,
            }
        end
        return #sceneVehicles
    end,
    getObject = function(_, index) return sceneVehicles[index + 1] end,
}

local function makeVehicle(id, pos)
    local v = {
        pos = pos, id = id, active = 1, alpha = 1, speed = vec3(13.3, 0, 0),
        getID = function(self) return self.id end,
        getPosition = function(self) return self.pos end,
        getDirectionVector = function() return vec3(1, 0, 0) end,
        getVelocity = function(self) return { length = function() return math.abs(self.speed.x) end } end,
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
            self.active = value
            trace[#trace + 1] = value == 1 and "activate" or "deactivate"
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
        queueLuaCommand = function(self, cmd) self.ai = cmd end,
        delete = function(self) objects[self.id] = nil; self.deleted = true end,
    }
    objects[id] = v
    return v
end

local drivers = {}
extensions = {
    MPVehicleGE = {
        getVehicleByGameID = function(id) return records[ids[id]] end,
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
    return { parts = {} }
end
spawn = { spawnVehicle = function(model, config, pos, _, options)
    assert(model == "simple_traffic" and type(config.parts) == "table" and config.licenseName == "BJGPOOL")
    assert(options.licenseText == config.licenseName and options.autoEnterVehicle == false and pos.z == -490)
    spawns = spawns + 1
    return makeVehicle(spawns, pos)
end }
beamjoy_vehicles = { markVehicleAsAi = function(id) marks = marks + 1; assert(objects[id]) end }
beamjoy_traffic = { data = { backend = "ghost" }, isNativeIdle = function() return true end }
beamjoy_communications = {
    addHandler = function(event, callback) rx[event] = callback; return event end,
    removeHandler = function(event) rx[event] = nil end,
    send = function(event, ...) tx[#tx + 1] = { event, ... } end,
}
beamjoy_communications_ui = { addHandler = function() end, send = function() end }
FS = { fileExists = function() return true end }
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
MatrixF = function() return { setColumn = function() end } end
createObject = function(kind)
    assert(kind == "TSStatic")
    local obj = {
        setField = function() end, registerObject = function() end, setTransform = function() end,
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
rx.ghostTrafficState({ active = true, generation = 5 })
rx.ghostTrafficPoolQuota(4, 25)
rx.ghostTrafficPoolQuota(5, 2)
player = vec3(10, 20, 10)
local function tick(dt) service.onUpdate(dt, dt) end
tick(1)
tick(1)
assert(spawns == 1 and marks == 1 and not last("ghostTrafficPoolRegister"), "only one unresolved spawn at a time")
publishVehicle(1, "1-0")
tick(0.1)
local owner = objects[1]
assert(owner.pos.z == -490 and owner.speed.x == 0 and owner.active == 1 and owner.ai == 'ai.setMode("disabled")')
assert(not last("ghostTrafficPoolRegister"), "the slot is advertised after deactivation")
tick(0.01)
assert(owner.active == 0 and owner.speed.x == 0)
assert(last("ghostTrafficPoolRegister")[3] == 0)
rx.ghostTrafficRealState(5, { serverVID = "1-0", active = false })
tick(1)
tick(1)
assert(spawns == 2 and marks == 2)
publishVehicle(2, "1-1")
tick(0.1)
rx.ghostTrafficRealState(5, { serverVID = "1-1", active = false })
for _ = 1, 4 do tick(1) end
assert(spawns == 2, "steady quota does not spawn repeatedly")

rx.ghostTrafficRealState(5, { serverVID = "2-0", active = false })
local remote = makeVehicle(20, vec3(25, 20, -490))
publishVehicle(20, "2-0")
tick(0.1)
assert(remote.active == 0, "a parked notification survives remote spawn delay")
local row1, row2 = { 100, 250, 200, 90, 90, 0 }, { 101, 400, 200, 90, 570, 0 }
drawSnapshot({ row1, row2 }, 1)
rx.ghostTrafficPoolAvailability(5, 0)
rx.ghostTrafficPoolAvailability(4, 2)
tick(0.5)
assert(#statics == 2 and not last("ghostTrafficPromote"), "an exhausted pool suppresses promotion requests")
rx.ghostTrafficPoolAvailability(5, 2)
local blocker = makeVehicle(21, vec3(26, 20, 10))
local secondBlocker = makeVehicle(22, vec3(50, 20, 10))
tick(0.35)
assert(not last("ghostTrafficPromote"), "both candidates are within ten metres of a real car")
blocker:delete()
secondBlocker:delete()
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
roads.closest = function(x, y, hx, hy, radius)
    if radius ~= 25 then return savedClosest(x, y, hx, hy, radius) end
end
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = true, pose = row1, lease = 1 })
tick(0.01)
assert(remote.active == 0 and ghostHides == oldHide, "observer waits for a road before waking the parked car")
roads.closest = savedClosest
roads.profile = function() return 11 end
trace = {}
tick(0.01)
assert(table.concat(trace, ",") == "activate,reset,teleport", "observer enables physics before resetting and placing the car")
assert(remote.active == 1 and remote.speed.x == 0 and remote.pos.x == 25 and remote.pos.y == 20
    and remote.pos.z == 11.35 and ghostHides == oldHide + 1)
trace = {}
tick(0.01)
assert(#trace == 0, "observer wakes the same physical object only once")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = false, pose = row1 })
assert(remote.active == 0)
local oldShow = ghostShows
tick(0.01)
assert(ghostShows > oldShow and #statics == 2, "demotion restores the pooled ghost")

-- An already active, rematerialized remote can still be underground.
remote = makeVehicle(20, vec3(25, 20, -490))
rx.ghostTrafficPoolRemove(5, "2-0")
roads.profile = function() roads.profile = savedProfile end
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = true, pose = row1, lease = 2 })
tick(0.01)
assert(remote.active == 1 and remote.pos.z == 10.35, "observer falls back to the road edge height")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = false, pose = row1 })
tick(0.01)

oldHide = ghostHides
remote = makeVehicle(20, vec3(25, 20, 0 / 0))
rx.ghostTrafficPoolRemove(5, "2-0")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = true, pose = row1, lease = 3 })
trace = {}
tick(0.01)
assert(table.concat(trace, ",") == "activate" and ghostHides == oldHide, "NaN is neither a parking depth nor a valid pose")
remote.pos = vec3(0, 0, 0)
tick(0.01)
assert(ghostHides == oldHide, "an unresolved zero pose does not hide the ghost")
remote.pos = vec3(25, 20, 10)
tick(0.01)
assert(ghostHides == oldHide + 1, "valid remote pose hides the ghost in the same update")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = false, pose = row1 })
assert(remote.active == 0)
oldShow = ghostShows
tick(0.01)
assert(ghostShows > oldShow and #statics == 2, "demotion restores the pooled ghost")

-- A failed road lookup must leave the owner parked, and a later demotion must park it again.
roads.closest = function() return nil end
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = row2, lease = 2 })
tick(0.01)
assert(owner.active == 0 and owner.pos.z == -490, "failed surface lookup never activates owner underground")
owner.active = 1
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = row2 })
assert(owner.active == 1 and owner.pos.z == -490, "demotion re-parks an owner that woke while marked parked")
tick(0.01)
assert(owner.active == 0)
roads.closest = savedClosest
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = row2, lease = 3 })
trace = {}
tick(0.01)
assert(table.concat(trace, ",") == "activate,hide,reset,teleport")
assert(owner.active == 1 and owner.pos.z == 10.35 and owner.speed.x == 0 and owner.alpha == 0)
tick(0.04)
assert(inserted == 0 and not last("ghostTrafficPromoteAck") and owner.speed.x == 0 and owner.alpha == 0)
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = row2 })
assert(owner.alpha == 1 and owner.speed.x == 0 and owner.pos.z == -490 and owner.active == 1)
tick(0.11)
assert(owner.active == 0 and inserted == 0 and not last("ghostTrafficPromoteAck"), "early demote cancels phase two")

rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = row2, lease = 4 })
tick(0.01)
tick(0.05)
assert(owner.alpha == 0 and owner.speed.x == 0)
tick(0.05)
assert(owner.alpha == 0 and owner.speed.x == 0, "owner waits beyond 0.10 seconds")
tick(0.021)
assert(owner.alpha == 1 and owner.speed.x == 25 and owner.ai == 'ai.setMode("traffic")')
assert(inserted == 1 and drivers[1].enableRespawn == false)
local ack = last("ghostTrafficPromoteAck")
assert(ack[2] == 5 and ack[3] == 101 and ack[4] == "1-0" and ack[5] == 4 and ack[6] == 10)
-- A rematerialized owner gets a fresh physics reset and reveal delay.
owner = makeVehicle(1, vec3(25, 20, -490))
tick(0.01)
assert(owner.alpha == 0 and owner.speed.x == 0)
tick(0.13)
assert(owner.alpha == 1 and owner.speed.x == 25)
for _, gap in ipairs({ 21, 13 }) do
    owner = makeVehicle(1, vec3(25, 20, -490))
    tick(0.01)
    blocker = makeVehicle(21, vec3(40 + gap, 20, 10))
    blocker.speed.x = 0
    tick(0.13)
    local expected = gap == 21 and 12.5 or 0
    assert(owner.alpha == 1 and owner.speed.x == expected, "phase two limits the launch for a car ahead")
    blocker:delete()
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
assert(count("ghostTrafficDemote") == 2, "the same slot can request demotion after four seconds")
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = row2 })
assert(owner.active == 1 and owner.pos.z == -490 and owner.speed.x == 0 and owner.ai == 'ai.setMode("disabled")')
tick(0.01)
assert(owner.active == 0 and removed == 1)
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
rx.ghostTrafficSimResume(5, 100, 550, 200, 90, 70)
tick(0.15)
assert(sim.snapshot()[1][2] == 550 and sim.snapshot()[1][5] == 0, "host reads active vehicles from the scene")
hostObstacle:delete()
packet = { "foci", 5, 1, 1, 1, { { 2, 60, 20 } } }
receive("foci")
rx.ghostTrafficSimResume(5, 100, 550, 200, 90, 70)
tick(0.15)
assert(sim.snapshot()[1][2] == 550 and sim.snapshot()[1][5] == 0, "host also uses foci with no scene vehicle")

service.onClientEndMission()
assert(owner.deleted and not next(drivers) and not next(sim.snapshot()))
for _, object in ipairs(statics) do assert(object.deleted) end
local late = makeVehicle(21, vec3(30, 20, 10))
publishVehicle(21, "2-0")
service.onUpdate(1, 1)
assert(late.active == 1, "clear drops old parked server IDs")
service.onExtensionUnloaded()
assert(not receive and not next(rx), "unload removes pool and simulation handlers")
print("ghost traffic pool client regression PASS")
