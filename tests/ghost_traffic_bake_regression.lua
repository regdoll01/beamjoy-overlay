-- SPDX-License-Identifier: GPL-3.0-only
local ffi = require("ffi")
ffi.cdef("typedef struct { unsigned int materialId, startIndex, indexCount; } gpuPrimitive_t;")

local vector = {}
local vectorMeta = { __index = vector }
function vec3(x, y, z) return setmetatable({ x = x, y = y, z = z }, vectorMeta) end
function vector:dot(v) return self.x * v.x + self.y * v.y + self.z * v.z end
function vector:cross(v)
    return vec3(self.y * v.z - self.z * v.y, self.z * v.x - self.x * v.z, self.x * v.y - self.y * v.x)
end
function vector:normalized()
    local length = math.sqrt(self:dot(self))
    return vec3(self.x / length, self.y / length, self.z / length)
end

local function buffer(values)
    return function(_, target)
        for i, value in ipairs(values) do target[i - 1] = value end
    end
end

local function mockMesh(heights, parts)
    local positions, indices, submeshes, materials = {}, {}, {}, {}
    for i, z in ipairs(heights) do
        local offset = #positions
        positions[offset + 1], positions[offset + 2], positions[offset + 3] = i, z, 0
    end
    for i, part in ipairs(parts) do
        local name, material, a, b, c = unpack(part)
        local start = #indices
        indices[start + 1], indices[start + 2], indices[start + 3] = a - 1, b - 1, c - 1
        materials[i] = material
        submeshes[i] = { meshName = name, primitivesCount = 1, primitivesGet = function(_, primitives)
            primitives[0].materialId = i - 1
            primitives[0].startIndex = start
            primitives[0].indexCount = 3
        end }
    end
    return {
        verticesCount = #heights, normalsCount = #heights, uv1Count = #heights, indicesCount = #indices,
        flexmeshesCount = #submeshes, propmeshesCount = 0,
        verticesGet = buffer(positions), indicesGet = buffer(indices),
        normalsGet = buffer({}), uv1Get = buffer({}), free = function() end,
        flexmeshes = function(_, i) return submeshes[i + 1] end,
    }, materials
end

local bake = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTrafficBake.lua")
local directory = "/settings/beamjoy/ghostTraffic/"
local configPath = directory .. "simple.traffic_etkc_eu_kc4_v6.dae"
local fallbackPath = directory .. "simple.traffic_vivace_base_v6.dae"
local catalog = { { model = "simple_traffic", config = "etkc_eu_kc4" } }
local files
extensions = { MPVehicleGE = { onVehicleSpawned = function() end } }
function quat() return {} end
function jsonReadFile() return { parts = {} } end
FS = {
    fileExists = function(_, path)
        assert(path:match("_v6%.dae$"), "unexpected cache lookup: " .. path)
        return files[path] ~= nil
    end,
    directoryCreate = function() end,
}
function writeFile(path, data) files[path] = data end

local function runBake(heights, parts, entries, path)
    local mesh, materials = mockMesh(heights, parts)
    GPUMesh = { bng_getGPUMesh = function() return mesh end }
    spawn = { spawnVehicle = function()
        return {
            getID = function() return 1 end,
            delete = function() end,
            getMaterialNames = function() return materials end,
            getDirectionVector = function() return vec3(0, 1, 0) end,
            getDirectionVectorUp = function() return vec3(0, 0, 1) end,
        }
    end }
    files = {}
    bake.setCatalog(entries)
    local shapes = bake.update(1, vec3(0, 0, 0), true)
    assert(shapes.default == path and files[path], "missing baked DAE: " .. path)
    return files[path]
end

local function assertZRange(dae, material, expectedMin, expectedMax)
    local min, max = math.huge, -math.huge
    for geometry in dae:gmatch("<geometry .-</geometry>") do
        if geometry:find('<triangles material="' .. material .. '"', 1, true) then
            local positions = assert(geometry:match('<float_array id="ghost%d+p%-a"[^>]*>([^<]+)'))
            for z in positions:gmatch("%S+ %S+ (%S+)") do
                min, max = math.min(min, tonumber(z)), math.max(max, tonumber(z))
            end
        end
    end
    assert(min == expectedMin and max == expectedMax,
        string.format("%s Z range: expected %s..%s, got %s..%s", material, expectedMin, expectedMax, min, max))
end

local dae = runBake({ 0, 0.365, 1.008, 0.7, 0.1 }, {
    { "body", "traffic_main", 1, 2, 4 },
    { "traffic_wheels", "rubber", 2, 3, 2 },
    { "spare_wheel", "spare_trim", 5, 4, 5 },
}, catalog, configPath)
assertZRange(dae, "rubber", 0, 0.643)
assertZRange(dae, "traffic_main", -0.365, 0.335)
assertZRange(dae, "spare_trim", -0.265, 0.335)

dae = runBake({ 0, 0.365, 1.008 }, {
    { "body", "traffic_main", 1, 2, 3 },
    { "detail", "TRAFFIC_TYRES", 2, 3, 2 },
}, catalog, configPath)
assertZRange(dae, "TRAFFIC_TYRES", 0, 0.643)

dae = runBake({ -0.25, 0.5, 0.75 }, { { "body", "traffic_paint", 1, 2, 3 } }, {}, fallbackPath)
assertZRange(dae, "traffic_paint", 0, 1)
bake.setCatalog(catalog)
local cached = bake.update(0, nil, false)
assert(cached.default == fallbackPath and cached[1] == nil, "v6 fallback cache is reused")

local customPath = directory .. "agent.traffic_eu2_am5panda_base_v6.dae"
local customCatalog = { { model = "agent_traffic", config = "eu2_am5panda_base" } }
dae = runBake({ 0, 0.35, 1.2 }, {
    { "body", "am5eunew1", 1, 2, 3 },
    { "body", "am5eu2_white", 1, 2, 3 },
    { "body", "am5expressc_camper", 1, 2, 3 },
    { "body", "am5eu2_glass", 1, 2, 3 },
    { "body", "am5eu2_lightglass", 1, 2, 3 },
    { "wheel_fl", "tire_01a", 1, 2, 3 },
    { "body", "am5eunew1_badges", 1, 2, 3 },
    { "body", "am5eu2_mirror", 1, 2, 3 },
    { "body", "am5eu2_underbody", 1, 2, 3 },
    { "body", "am5eu2_rearlights_light", 1, 2, 3 },
    { "body", "traffic_main", 1, 2, 3 },
}, customCatalog, customPath)
local levels = {}
for lod, material in dae:gmatch('<node id="ghost%d+_L(%d+)"[^>]+>.-symbol="([^"]+)"') do
    levels[material] = (levels[material] or "") .. " " .. lod
end
for _, material in ipairs({
    "am5eunew1", "am5eu2_white", "am5expressc_camper", "am5eu2_glass", "am5eu2_lightglass", "tire_01a",
}) do
    assert(levels[material] == " 110 45 18", material .. " expected L110/L45/L18, got " .. tostring(levels[material]))
end
for _, material in ipairs({
    "am5eunew1_badges", "am5eu2_mirror", "am5eu2_underbody", "am5eu2_rearlights_light",
}) do
    assert(levels[material] == " 110", material .. " expected L110 only, got " .. tostring(levels[material]))
end
assert(levels.traffic_main == " 110 45", "traffic_main expected L110/L45, got " .. tostring(levels.traffic_main))
