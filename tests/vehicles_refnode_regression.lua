-- Keep the shared teleport's legacy center offset unless a caller requests refNode placement.
local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
Table = function() return {} end
AddPreloadedDependencies = function() end

local vectorMeta = {}
vectorMeta.__index = vectorMeta
local function vector(x, y, z)
    return setmetatable({ x = x, y = y, z = z }, vectorMeta)
end
function vectorMeta.__add(a, b) return vector(a.x + b.x, a.y + b.y, a.z + b.z) end
function vectorMeta.__sub(a, b) return vector(a.x - b.x, a.y - b.y, a.z - b.z) end
function vectorMeta.__mul(a, b)
    if type(a) == "number" then return vector(a * b.x, a * b.y, a * b.z) end
    return vector(a.x * b, a.y * b, a.z * b)
end
vec3 = vector
quatFromDir = function() return { x = 0, y = 0, z = 0, w = 1 } end
local rotationMeta = { __mul = function(_, value) return value end }
local originalQuatFromDir = quatFromDir
quatFromDir = function(...)
    return setmetatable(originalQuatFromDir(...), rotationMeta)
end

local vehicles = dofile(testsDir .. "/../BeamJoyClient/lua/ge/extensions/beamjoy/vehicles.lua")
local moves, resets = {}, 0
local vehicle = {
    initialNodePosBB = { getCenter = function() return vector(0, 0, 0) end },
    getRefNodeId = function() return 42 end,
    getInitialNodePosition = function() return vector(0.41, 0, 0) end,
    setPosRot = function(_, x, y, z)
        moves[#moves + 1] = vector(x, y, z)
    end,
    resetBrokenFlexMesh = function() resets = resets + 1 end,
}
local point, direction, up = vector(10, 20, 30), vector(0, -1, 0), vector(0, 0, 1)
vehicles.setVehiclePositionRotation(vehicle, point, direction, up,
    { cling = false, safe = false, preserveRefNode = true })
assert(#moves == 2 and moves[2].x == 10 and moves[2].y == 20 and moves[2].z == 30
    and resets == 1, "preserveRefNode must place the refNode at the requested point")
print("PASS preserveRefNode keeps the requested refNode position")

moves, resets = {}, 0
vehicles.setVehiclePositionRotation(vehicle, vector(10, 20, 30), direction, up,
    { cling = false, safe = false })
assert(#moves == 2 and math.abs(moves[2].x - 10.41) < 0.0001
    and moves[2].y == 20 and moves[2].z == 30 and resets == 1,
    "default teleport must retain the centerToRefnode offset")
print("PASS default teleport retains the centerToRefnode offset")

-- Avalanche owns only its local props; ordinary cars and unrelated props retain Freeroam rules.
local protected, ghosted = {}, {}
local function mpVehicle(vid, model, kind)
    return { vid = vid, jbeam = model, type = kind, isLocal = true, isAi = false,
        veh = { froze = false } }
end
local avalancheProp = mpVehicle(101, "rocks", vehicles.TYPES.PROP)
local otherProp = mpVehicle(102, "rocks", vehicles.TYPES.PROP)
local car = mpVehicle(103, "pickup", vehicles.TYPES.CAR)
beamjoy_avalanche = { isOwnedProp = function(vid) return vid == avalancheProp.vid end }
beamjoy_players = { getSelf = function() return { froze = false } end }
camera = { CAMERAS = { FREE = "free" }, getCamera = function() return "orbit" end }
vehicles.applyRespawnProtection = function(vid) protected[#protected + 1] = vid end
local function replaceUpvalue(fn, target, replacement)
    for index = 1, 100 do
        local name, old = debug.getupvalue(fn, index)
        if not name then break end
        if name == target then debug.setupvalue(fn, index, replacement); return index, old end
    end
    error("missing upvalue " .. target)
end
local index, originalRegister = replaceUpvalue(vehicles.onVehicleSpawned, "registerVehicle",
    function(vid, callback) callback(vehicles.vehicles[vid]) end)
for _, item in ipairs({ avalancheProp, otherProp, car }) do
    vehicles.vehicles[item.vid] = item
    vehicles.onVehicleSpawned(item.vid)
end
debug.setupvalue(vehicles.onVehicleSpawned, index, originalRegister)
assert(#protected == 2 and protected[1] == 102 and protected[2] == 103,
    "spawn protects ordinary props and cars, not Avalanche props")
protected = {}
for _, item in ipairs({ avalancheProp, otherProp, car }) do vehicles.onVehicleResetted(item.vid) end
assert(#protected == 2 and protected[1] == 102 and protected[2] == 103,
    "reset protects ordinary props and cars, not Avalanche props")
local listMethods = {}
function listMethods:map(fn)
    local result = setmetatable({}, { __index = listMethods })
    for _, item in ipairs(self) do result[#result + 1] = fn(item) end
    return result
end
function listMethods:filter(fn)
    local result = setmetatable({}, { __index = listMethods })
    for _, item in ipairs(self) do if fn(item) then result[#result + 1] = item end end
    return result
end
function listMethods:forEach(fn) for _, item in ipairs(self) do fn(item) end end
beamjoy_config = { data = { Freeroam = { CollisionsMode = "forced", GhostNonRacers = true } } }
vehicles.reapplyDisplayAlpha = function() end
vehicles.setGhostReason = function(vid, reason) ghosted[#ghosted + 1] = { vid, reason } end
local owned = setmetatable({ avalancheProp, otherProp, car }, { __index = listMethods })
vehicles.onServerTick({ self = { vehicles = owned } })
assert(#ghosted == 8, "tick must apply four Freeroam reasons to two ordinary vehicles")
for _, call in ipairs(ghosted) do assert(call[1] ~= 101, "Avalanche prop must not be ghosted") end
print("PASS Avalanche props bypass spawn, reset, and tick ghosting")
