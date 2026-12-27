-- SPDX-License-Identifier: GPL-3.0-only
package.path = "BeamJoyClient/lua/?.lua;" .. package.path
local base = "ge/extensions/beamjoy/ghostTraffic"
local roads, sim, render = require(base .. "Roads"), require(base .. "Sim"), require(base .. "Render")
local rx, tx, objects, records, ids, trace = {}, {}, {}, {}, {}, {}
local spawns, marks, ghostHides, ghostShows, inserted, removed = 0, 0, 0, 0, 0, 0
local player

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
be = {
    getObjectByID = function(_, id) return objects[id] end,
    getPlayerVehicle = function() return player and { getPosition = function() return player end } end,
}

local function makeVehicle(id, pos)
    local v = {
        pos = pos, id = id, active = 1, alpha = 1,
        getID = function(self) return self.id end,
        getPosition = function(self) return self.pos end,
        getDirectionVector = function() return vec3(1, 0, 0) end,
        getVelocity = function() return { length = function() return 10 end } end,
        setPositionRotation = function(self, x, y, z) self.pos = vec3(x, y, z) end,
        setActive = function(self, value)
            self.active = value
            trace[#trace + 1] = { id, value }
        end,
        setMeshAlpha = function(self, value) self.alpha = value end,
        getRefNodeId = function() return 0 end,
        applyClusterVelocityScaleAdd = function(self, _, _, x, y, z) self.speed = vec3(x, y, z) end,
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

local statics = {}
createObject = function(kind)
    assert(kind == "TSStatic")
    local obj = {
        setField = function() end, registerObject = function() end, setPosRot = function() end,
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
assert(owner.pos.z == -490 and owner.active == 0 and owner.ai == 'ai.setMode("disabled")')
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
local row1, row2 = { 100, 250, 200, 90, 90, 0 }, { 101, 400, 200, 90, 70, 0 }
drawSnapshot({ row1, row2 }, 1)
tick(0.5)
assert(#statics == 2 and last("ghostTrafficPromote"), "nearby ghosts request promotion")
local oldHide = ghostHides
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = true, pose = row1, lease = 1 })
tick(0.01)
assert(remote.active == 1 and ghostHides == oldHide, "underground pose does not hide the ghost")
remote.pos = vec3(0, 0, 0)
tick(0.01)
assert(ghostHides == oldHide, "an unresolved zero pose does not hide the ghost")
remote.pos = vec3(25, 20, 10)
tick(0.01)
assert(ghostHides == oldHide + 1, "valid remote pose hides the ghost in the same update")
rx.ghostTrafficRealState(5, { ghostId = 100, serverVID = "2-0", active = false, pose = row1 })
assert(remote.active == 0)
local oldShow = ghostShows
tick(0.01)
assert(ghostShows > oldShow and #statics == 2, "demotion restores the pooled ghost")

-- A failed road lookup must leave the owner parked, and a later demotion must park it again.
local realVID, savedClosest = roads.closest, roads.closest
roads.closest = function() return nil end
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = row2, lease = 2 })
tick(0.01)
assert(owner.active == 0 and owner.pos.z == -490, "failed surface lookup never activates owner underground")
owner.active = 1
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = row2 })
assert(owner.active == 0 and owner.pos.z == -490, "demotion re-parks an owner that woke while marked parked")
roads.closest = savedClosest
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = row2, lease = 3 })
tick(0.01)
assert(owner.active == 1 and owner.pos.z > 10 and owner.speed.x == 7 and owner.alpha == 0)
assert(owner.ai == 'ai.setMode("traffic")' and inserted == 1 and drivers[1].enableRespawn == false)
assert(last("ghostTrafficPromoteAck")[3] == 101 and last("ghostTrafficPromoteAck")[4] == "1-0")
tick(0.11)
assert(owner.alpha == 1)
-- A rematerialized owner gets a fresh reveal delay.
local replacementOwner = makeVehicle(22, vec3(25, 20, -490))
records["1-0"].gameVehicleID = 22
roads.closest = savedClosest
-- Trigger a new promotion lease against the replacement object.
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = true, pose = row2, lease = 4 })
tick(0.01)
assert(replacementOwner.alpha == 0, "replacement owner is hidden during promotion")
tick(0.11)
assert(replacementOwner.alpha == 1, "replacement owner is revealed after the delay")
rx.ghostTrafficPoolQuota(5, 1)
tick(0.35)
assert(not objects[2] and objects[1], "quota reductions delete only idle owned vehicles")
player = vec3(300, 20, 10)
tick(1)
assert(last("ghostTrafficDemote")[3] == 101)
rx.ghostTrafficRealState(5, { ghostId = 101, serverVID = "1-0", active = false, pose = row2 })
assert(owner.active == 0 and owner.pos.z == -490 and owner.ai == 'ai.setMode("disabled")' and removed == 1)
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
