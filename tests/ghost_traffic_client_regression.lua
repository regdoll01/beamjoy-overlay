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

nodes = {
    a = { pos = vec3(-50, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(50, 0, 3) },
    d = { pos = vec3(0, -20, 3), links = { e = { inNode = "d", oneWay = true } } },
    e = { pos = vec3(0, 40, 3) },
}
assert(roads.build())
local function states()
    local result = {}
    for _, row in ipairs(sim.snapshot()) do result[row[1]] = row end
    return result
end

sim.restore({ { 1, -30, 0, 90, 140, 0 }, { 2, 20, 0, 90, 0, 0 } })
sim.advance(0.15)
local cars = states()
assert(cars[1][5] == 0 and cars[1][2] == -30, "stop behind a ghost on the next edge")

sim.restore({ { 1, -260, 0, 90, 140, 0 } })
sim.setObstacles({ { x = -5, y = 0, hx = 0, hy = 1, speed = 0 } })
sim.advance(0.15)
assert(states()[1][5] < 140, "brake for a stationary player even with a different heading")
for _ = 1, 60 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= -110, "stop with space before the player's car")
sim.setObstacles({ { x = -5, y = 0 } })
sim.restore({ { 1, -100, 0, 90, 100, 0 } })
sim.advance(0.15)
assert(states()[1][5] == 0, "a focus without heading is still an obstacle")
sim.setObstacles({})

sim.restore({ { 1, -40, 0, 90, 0, 0 }, { 2, 0, -40, 0, 0, 0 } })
sim.advance(0.15)
cars = states()
assert(cars[1][5] > 0 and cars[2][5] == 0, "only the lower ID proceeds at equal crossing distances")
for _ = 1, 40 do sim.advance(0.15) end
cars = states()
assert(cars[1][2] > 0 and cars[2][3] > 0, "both ghosts eventually clear the intersection")

sim.restore({ { 1, -200, 0, 90, 360, 0 }, { 2, -120, 0, 90, 0, 0 } })
sim.advance(0.15)
cars = states()
assert(cars[2][2] - cars[1][2] >= 60, "a fast follower cannot close the same-edge gap below six metres")

nodes = {
    a = { pos = vec3(240, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(250, 0, 3) },
}
assert(roads.build())
sim.reset()
sim.setFoci({ { 1, 0, 0 } })
sim.setObstacles({ { x = 245, y = 0 } })
assert(#sim.fill(1) == 0, "do not spawn beside a real car")
sim.setObstacles({})
assert(#sim.fill(1) == 1, "the same road can spawn traffic once clear")

-- Real car parked sideways across the lane (lateral = 3.0 m) still stops approaching ghost.
nodes = {
    a = { pos = vec3(-60, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true }, d = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(0, 50, 3) },
    d = { pos = vec3(60, 0, 3) },
}
assert(roads.build())
sim.reset()
sim.setObstacles({ { x = -10, y = 3.0, hx = 0, hy = 1, speed = 0 } })
sim.restore({ { 1, -350, 0, 90, 140, 0 } })
for _ = 1, 60 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= -170, "stop before a sideways real car protruding into the lane")

-- Ghost approaching a 90-degree turn stops for a real car parked just past the corner.
nodes = {
    a = { pos = vec3(-50, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(0, 50, 3) },
}
assert(roads.build())
sim.reset()
sim.setObstacles({ { x = 0, y = 8, hx = 0, hy = 1, speed = 0 } })
sim.restore({ { 1, -180, 0, 90, 120, 0 } })
for _ = 1, 50 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= 0, "stop before turning into a real car on the next edge")

-- Graph junction (#edge.next >= 2) yields to a real car occupying the intersection.
nodes = {
    a = { pos = vec3(-50, 0, 3), links = { b = { inNode = "a", oneWay = true } } },
    b = { pos = vec3(0, 0, 3), links = { c = { inNode = "b", oneWay = true }, d = { inNode = "b", oneWay = true } } },
    c = { pos = vec3(50, 0, 3) },
    d = { pos = vec3(0, 50, 3) },
}
assert(roads.build())
sim.reset()
sim.setObstacles({ { x = 3, y = 6, hx = 1, hy = 0, speed = 0 } })
sim.restore({ { 1, -200, 0, 90, 100, 0 } })
for _ = 1, 50 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= -60, "yield before entering an occupied junction")
sim.setObstacles({})

-- Traffic signal red light stops the ghost before the stop line.
sim.setSignals({ a = { b = { { action = 2, pos = vec3(-5, 0, 3) } } } })
sim.restore({ { 1, -250, 0, 90, 120, 0 } })
for _ = 1, 50 do sim.advance(0.15) end
cars = states()
assert(cars[1][5] == 0 and cars[1][2] <= -80, "stop at a red traffic signal")
sim.setSignals(nil)

-- Spawn ring keeps new ghosts in [140, 340] m and despawns past 420 m.
nodes = {
    nearA = { pos = vec3(80, 0, 3), links = { nearB = { inNode = "nearA", oneWay = true } } },
    nearB = { pos = vec3(100, 0, 3) },
    midA = { pos = vec3(180, 0, 3), links = { midB = { inNode = "midA", oneWay = true } } },
    midB = { pos = vec3(280, 0, 3) },
    farA = { pos = vec3(380, 0, 3), links = { farB = { inNode = "farA", oneWay = true } } },
    farB = { pos = vec3(400, 0, 3) },
}
assert(roads.build())
sim.reset()
sim.setFoci({ { 1, 0, 0 } })
for _ = 1, 30 do sim.fill(10) end
for _, row in ipairs(sim.snapshot()) do
    local d = math.sqrt((row[2] / 10) ^ 2 + (row[3] / 10) ^ 2)
    assert(d >= 140 and d <= 340, "spawned ghost sits inside the 140-340 m ring")
end
assert(#sim.snapshot() > 0)
sim.restore({ { 1, 4500, 0, 90, 100, 0 } })
sim.fill(1)
for _, row in ipairs(sim.snapshot()) do
    assert(row[1] ~= 1, "ghost beyond 420 m despawns")
end

local allocated, deleted = 0, 0
local position
MatrixF = function()
    return { setColumn = function(self, index, value) self[index] = value end }
end
ColorF = function(r, g, b, a)
    return { asLinear4F = function() return { r, g, b, a } end }
end
createObject = function(kind)
    assert(kind == "TSStatic")
    allocated = allocated + 1
    return {
        setField = function(_, name, _, value)
            if name == "collisionType" then assert(value == "None") end
        end,
        registerObject = function(self)
            assert(self.dynamic and self.useInstanceRenderData)
        end,
        setTransform = function(_, transform) position = transform[3] end,
        setHidden = function(self, hidden)
            if not hidden then
                assert(self.instanceColor[4] == 1 and self.instanceColor1[4] == 1 and self.instanceColor2[4] == 1)
            end
        end,
        delete = function() deleted = deleted + 1 end,
    }
end
scenetree = { findObject = function() end }
nodes = {
    a = { pos = vec3(-20, 12, 3), radius = 4, links = { b = { inNode = "a" } } },
    b = { pos = vec3(20, 12, 3), radius = 4 },
}
assert(roads.build())
render.receive({ { 3, 0, 100, 359, 100, 0 } })
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(allocated == 1 and rays == 1 and position.z == 3)
render.receive({ { 3, 80, 100, 1, 100, 0 } })
render.update(1 / 6, vec3(0, 0, 3), "traffic.dae")
local pose = render.getPose(3)
assert(math.abs(pose.x - 4) < 0.001 and math.abs(pose.yaw - 360) < 0.001)
render.hideGhost(3)
render.update(0, vec3(0, 0, 3), "traffic.dae")
render.showGhost(3)
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(allocated == 1, "TSStatic reused across visibility changes")
local raysBeforeShell = rays
render.setShell(3, 12, 14, 5, 1, 0)
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(rays == raysBeforeShell and position.x == 12 and position.y == 14 and position.z == 5, "shell draws directly without raycast")
render.receive({})
render.update(0, vec3(0, 0, 3), "traffic.dae")
assert(position.x == 12 and position.y == 14 and position.z == 5, "shell survives missing snapshot row until hidden")
render.hideGhost(3)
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

local ffi = require("ffi")
ffi.cdef("typedef struct { unsigned int materialId, startIndex, indexCount; } gpuPrimitive_t;")
local vectors = {}
function vectors:dot(v) return self.x * v.x + self.y * v.y + self.z * v.z end
function vectors:cross(v)
    return vec3(self.y * v.z - self.z * v.y, self.z * v.x - self.x * v.z, self.x * v.y - self.y * v.x)
end
function vectors:normalized()
    local length = math.sqrt(self:dot(self))
    return vec3(self.x / length, self.y / length, self.z / length)
end
local vectorMeta = { __index = vectors }
vec3 = function(x, y, z) return setmetatable({ x = x, y = y, z = z }, vectorMeta) end
local function buffer(values)
    return function(_, target)
        for i, value in ipairs(values) do target[i - 1] = value end
    end
end
GPUMesh.bng_getGPUMesh = function()
    return {
        verticesCount = 3, normalsCount = 3, uv1Count = 3, indicesCount = 3,
        flexmeshesCount = 1, propmeshesCount = 0,
        verticesGet = buffer({ 0, -1, 0, 1, -1, 0, 0, 0, -1 }),
        normalsGet = buffer({ 0, 0, 1, 0, 0, 1, 0, 0, 1 }),
        uv1Get = buffer({ 0, 0.25, 1, 0, 0, 1 }), indicesGet = buffer({ 0, 1, 2 }),
        flexmeshes = function()
            return { meshName = "body", primitivesCount = 1,
                primitivesGet = function(_, primitives) primitives[0].indexCount = 3 end }
        end,
        free = function() end,
    }
end
spawn.spawnVehicle = function()
    return {
        getID = function() return 9 end, delete = function() end,
        getMaterialNames = function() return { "traffic_paint" } end,
        getDirectionVector = function() return vec3(0, 1, 0) end,
        getDirectionVectorUp = function() return vec3(0, 0, 1) end,
    }
end
local dae, shape
FS.directoryCreate = function() end
FS.fileExists = function(_, path) return path == shape or path == "/settings/beamjoy/ghostTraffic/vivace_base_v2.dae" end
writeFile = function(path, data) shape, dae = path, data end
assert(bake.update(1, vec3(0, 0, 0), true) == "/settings/beamjoy/ghostTraffic/vivace_base_v3.dae"
    and shape == "/settings/beamjoy/ghostTraffic/vivace_base_v3.dae")
local matrix = '<matrix>1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1</matrix>'
for _, name in ipairs({ "ghost1_L2", "base00", "start01", "nulldetail1" }) do
    assert(dae:find('id="' .. name .. '" name="' .. name .. '" type="NODE">' .. matrix, 1, true))
end
assert(dae:find('<material id="traffic_paint" name="traffic_paint">', 1, true))
assert(dae:find('<triangles material="traffic_paint"', 1, true))
assert(dae:find('symbol="traffic_paint" target="#traffic_paint"', 1, true))
assert(dae:find("0.00000 0.00000 0.00000 1.00000 0.00000 0.00000 0.00000 1.00000 1.00000", 1, true))
assert(dae:find("0.00000 0.75000 1.00000 1.00000 0.00000 0.00000", 1, true))
bake.reset()
local materialPath = "/vehicles/simple_traffic/main.materials.json"
local loadedMaterial
FS.findFiles = function() return { materialPath } end
loadJsonMaterialsFile = function(path) loadedMaterial = path end
assert(bake.update(0, nil, false) == shape and loadedMaterial == materialPath, "cache hit loads stock materials")

local snapHandler, statePublishes = nil, 0
local malformedPacket, newIds, handlers, meta = nil, {}, {}, {}
local function noop() end
package.loaded["ge/extensions/beamjoy/ghostTrafficRoads"] = { reset = noop, build = function() return true end }
package.loaded["ge/extensions/beamjoy/ghostTrafficSim"] = {
    reset = noop, setFoci = noop, setObstacles = noop, restore = noop, advance = noop, snapshot = function() return {} end,
    fill = function() return newIds end,
}
package.loaded["ge/extensions/beamjoy/ghostTrafficRender"] = { reset = noop, update = noop }
package.loaded["ge/extensions/beamjoy/ghostTrafficBake"] = { reset = noop, update = noop }
AddEventHandler = function(_, callback) snapHandler = callback end
jsonDecode = function() return malformedPacket end
jsonEncode = function() return "[]" end
TriggerServerEvent = noop
getCameraPosition = noop
be.getPlayerVehicle = noop
be.getObjectCount = function() return 0 end
beamjoy_communications = {
    addHandler = function(name, callback) handlers[name] = callback; return name end,
    removeHandler = noop,
    send = function(name, gen, ids)
        if name == "ghostTrafficMeta" then meta[#meta + 1] = { gen, ids } end
    end,
}
beamjoy_communications_ui = {
    send = function(name) assert(name == "BJGhostTrafficState"); statePublishes = statePublishes + 1 end,
    addHandler = function() end,
}
beamjoy_ghostTrafficPool = require("ge/extensions/beamjoy/ghostTrafficPool")
local ghostTraffic = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTraffic.lua")
ghostTraffic.onInit()
handlers.ghostTrafficState({ active = true, generation = 5, maxGhosts = 20 })
for _, bad in ipairs({ { "snapshot", 5, "bad", 1, 1, {} }, { "snapshot", 5, 1, "bad", 1, {} },
    { "snapshot", 5, 1, 1, "bad", {} } }) do
    malformedPacket = bad
    assert(pcall(snapHandler, "malformed"), "malformed snapshot fields are ignored")
end
handlers.ghostTrafficHostAssign({ generation = 5, lastSnapshot = {}, foci = {} })
newIds = { 42, 42 }
ghostTraffic.onUpdate(4)
assert(#meta == 0)
ghostTraffic.onUpdate(1)
assert(#meta == 1 and meta[1][1] == 5 and #meta[1][2] == 1 and meta[1][2][1] == 42)
ghostTraffic.onUpdate(6)
assert(#meta == 1, "already sent IDs are never repeated in this generation")
newIds = { 42, 43 }
ghostTraffic.onUpdate(1)
assert(#meta == 2 and #meta[2][2] == 1 and meta[2][2][1] == 43)
newIds = { 44 }
ghostTraffic.onUpdate(4)
assert(#meta == 2, "new IDs wait until five seconds elapse since the previous batch")
ghostTraffic.onUpdate(1)
assert(#meta == 3 and meta[3][2][1] == 44)
handlers.ghostTrafficHostAssign({ generation = 6, lastSnapshot = {}, foci = {} })
ghostTraffic.onUpdate(5)
assert(#meta == 4 and meta[4][1] == 6 and meta[4][2][1] == 44)
ghostTraffic.onClientEndMission()
assert(statePublishes > 0, "clear publishes inactive state")
print("ghost traffic client regression PASS")
