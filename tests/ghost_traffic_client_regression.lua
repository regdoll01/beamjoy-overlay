-- SPDX-License-Identifier: GPL-3.0-only
package.path = "BeamJoyClient/lua/?.lua;" .. package.path
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local sim = require("ge/extensions/beamjoy/ghostTrafficSim")
local render = require("ge/extensions/beamjoy/ghostTrafficRender")
local nodes = {}
local rays = 0
map = { getMap = function() return { nodes = nodes } end }
vec3 = function(x, y, z) return { x = x, y = y, z = z } end
castRayStatic = function() rays = rays + 1; return 3 end

for _, offset in ipairs({ 0, 2500 }) do
    for line = 1, 3 do
        for i = -12, 12 do
            local id = offset .. ":" .. line .. ":" .. i
            nodes[id] = { pos = vec3(offset + i * 50, line * 12, 3), radius = 4,
                links = i < 12 and { [offset .. ":" .. line .. ":" .. (i + 1)] = { inNode = id } } or {} }
        end
    end
end
assert(roads.build())
math.randomseed(19)
sim.setFoci({ { 1, 0, 0 }, { 2, 2500, 0 } })
for _ = 1, 100 do sim.fill(36) end
local rows = sim.snapshot()
local left, right, seen = 0, 0, {}
for _, row in ipairs(rows) do
    assert(not seen[row[1]])
    seen[row[1]] = true
    if row[2] > 12500 then right = right + 1 else left = left + 1 end
end
assert(left > 5 and right > 5 and #rows <= 36, "both bubbles populated within budget")
assert(rays == 0, "simulation has no raycasts")
sim.restore(rows)
assert(#sim.snapshot() == #rows, "handoff projects existing IDs onto lanes")
sim.restore({ { 1, -4000, 100, 90, 120, 0 }, { 2, 25000, 100, 90, 120, 0 } })
sim.setFoci({ { 1, -75, 0 }, { 2, 75, 0 } })
sim.fill(36)
seen = {}
for _, row in ipairs(sim.snapshot()) do
    assert(not seen[row[1]])
    seen[row[1]] = true
end
assert(seen[1] and not seen[2], "keep if near either converging focus; cull distant bubble")
local edge = roads.closest(10, 10, 1, 0, 10)
assert(edge and edge.dx > 0)
sim.advance(0.1)
assert(rays == 0)

local allocated, deleted = 0, 0
local position
createObject = function(kind)
    assert(kind == "TSStatic")
    allocated = allocated + 1
    return {
        setField = function(_, name, _, value)
            if name == "collisionType" then assert(value == "None") end
        end,
        registerObject = function() end,
        setPosRot = function(_, x, y, z) position = { x, y, z } end,
        setHidden = function() end,
        delete = function() deleted = deleted + 1 end,
    }
end
scenetree = { findObject = function() end }
render.receive({ { 3, 0, 100, 359, 100, 0 } })
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(allocated == 1 and rays == 1 and position[3] == 3)
render.receive({ { 3, 80, 100, 1, 100, 0 } })
render.update(1 / 6, vec3(0, 0, 3), "traffic.dae")
local pose = render.getPose(3)
assert(math.abs(pose.x - 4) < 0.001 and math.abs(pose.yaw - 360) < 0.001)
render.hideGhost(3)
render.update(0, vec3(0, 0, 3), "traffic.dae")
render.showGhost(3)
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(allocated == 1, "TSStatic reused across visibility changes")
render.receive({})
render.reset()
assert(deleted == allocated, "teardown also deletes pooled TSStatic objects")

local configReads, spawnCalls, bakeLogs = {}, 0, {}
jsonReadFile = function(path)
    configReads[#configReads + 1] = path
    return { parts = {} }
end
log = function(level, _, message) bakeLogs[#bakeLogs + 1] = { level, message } end
extensions = { MPVehicleGE = { onVehicleSpawned = function() end }, hookUpdate = function() end }
be = { getObjectByID = function() end }
FS = { fileExists = function() return false end }
GPUMesh = { bng_getGPUMesh = function() return nil end }
quat = function(...) return {...} end
spawn = { spawnVehicle = function(_, vehicleConfig)
    spawnCalls = spawnCalls + 1
    assert(type(vehicleConfig) == "table" and vehicleConfig.parts, "spawn receives config table")
    if spawnCalls == 1 then return nil end
    return { getID = function() return 9 end, delete = function() end }
end }
serialize = function() error("serialize must not be used for spawn config") end
local bake = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTrafficBake.lua")
bake.update(1, vec3(0, 0, 0), true)
assert(configReads[1] == "/vehicles/simple_traffic/vivace_base.pc", "jsonReadFile uses VFS-rooted path")
assert(spawnCalls == 1 and #bakeLogs > 0, "failed spawn is logged")
bake.update(2, vec3(0, 0, 0), true)
assert(spawnCalls == 2, "spawn retries after cooldown")
bake.reset()
local snapHandler, statePublishes = nil, 0
local malformedPacket
package.loaded["ge/extensions/beamjoy/ghostTrafficRoads"] = { reset = function() end }
package.loaded["ge/extensions/beamjoy/ghostTrafficSim"] = { reset = function() end }
package.loaded["ge/extensions/beamjoy/ghostTrafficRender"] = { reset = function() end }
package.loaded["ge/extensions/beamjoy/ghostTrafficBake"] = { reset = function() end }
AddEventHandler = function(_, callback) snapHandler = callback end
jsonDecode = function() return malformedPacket end
beamjoy_communications = {
    addHandler = function() return 1 end, removeHandler = function() end,
}
beamjoy_communications_ui = {
    send = function(name) assert(name == "BJGhostTrafficState"); statePublishes = statePublishes + 1 end,
    addHandler = function() end,
}
beamjoy_ghostTrafficPool = require("ge/extensions/beamjoy/ghostTrafficPool")
local ghostTraffic = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTraffic.lua")
ghostTraffic.onInit()
beamjoy_communications.addHandler = function(name, callback)
    if name == "ghostTrafficState" then callback({ active = true, generation = 5, maxGhosts = 20 }) end
    return 1
end
ghostTraffic.onInit()
for _, bad in ipairs({ { "snapshot", 5, "bad", 1, 1, {} }, { "snapshot", 5, 1, "bad", 1, {} },
    { "snapshot", 5, 1, 1, "bad", {} } }) do
    malformedPacket = bad
    assert(pcall(snapHandler, "malformed"), "malformed snapshot fields are ignored")
end
ghostTraffic.onClientEndMission()
assert(statePublishes > 0, "clear publishes inactive state")
print("ghost traffic client regression PASS")
