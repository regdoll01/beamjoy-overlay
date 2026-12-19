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
