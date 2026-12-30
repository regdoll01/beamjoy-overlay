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
local configPath = directory .. "simple.traffic_etkc_eu_kc4_v7.dae"
local fallbackPath = directory .. "simple.traffic_vivace_base_v7.dae"
local catalog = { { model = "simple_traffic", config = "etkc_eu_kc4" } }
local files, checkedPaths
local materialObjects, cloneCreates = {}, 0
local beforeRegister
scenetree = { findObject = function(name) return materialObjects[name] end }
function createObject(class)
    assert(class == "Material")
    cloneCreates = cloneCreates + 1
    local object = { fields = {} }
    function object:getField(name) return self.fields[name] end
    function object:setField(name, _, value)
        assert(not self.registered, "clone fields must be set before registration")
        self.fields[name] = value
    end
    function object:registerObject(name)
        assert(not materialObjects[name], "duplicate material object")
        if beforeRegister then beforeRegister(name) end
        self.registered = true
        materialObjects[name] = self
        return true
    end
    return object
end
local originalHook = function() end
local playerPosition = vec3(0, 0, 0)
extensions = { MPVehicleGE = { onVehicleSpawned = originalHook } }
function quat() return {} end
function jsonReadFile() return { parts = {} } end
FS = {
    fileExists = function(_, path)
        assert(path:match("_v7%.dae$"), "unexpected cache lookup: " .. path)
        checkedPaths[#checkedPaths + 1] = path
        return files[path] ~= nil
    end,
    directoryCreate = function() end,
}
function writeFile(path, data) files[path] = data end

local originalOpen = io.open
local function openCache(path, mode)
    assert(mode == "rb")
    local data = files[path]
    if data == nil then return nil end
    local position = 0
    return {
        read = function(_, count)
            assert(type(count) == "number" and count <= 256, "cache reads must be bounded")
            if position >= #data then return nil end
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
io.open = openCache

local function setupBake(heights, parts, entries)
    local mesh, materials = mockMesh(heights, parts)
    local calls = { captured = 0, freed = 0, deleted = 0 }
    mesh.free = function() calls.freed = calls.freed + 1 end
    GPUMesh = { bng_getGPUMesh = function()
        calls.captured = calls.captured + 1
        return mesh
    end }
    spawn = { spawnVehicle = function()
        return {
            getID = function() return 1 end,
            delete = function() calls.deleted = calls.deleted + 1 end,
            getMaterialNames = function() return materials end,
            getDirectionVector = function() return vec3(0, 1, 0) end,
            getDirectionVectorUp = function() return vec3(0, 0, 1) end,
        }
    end }
    files, checkedPaths = {}, {}
    return bake.setCatalog(entries), calls
end

local function runBake(heights, parts, entries, path)
    local shapes, calls = setupBake(heights, parts, entries)
    for _ = 1, #entries + 1 do bake.update(0, playerPosition, true) end
    assert(calls.captured == 0 and not files[path], "queue preparation has its own ticks")

    bake.update(1, playerPosition, true)
    assert(calls.captured == 1 and calls.freed == 1 and not files[path], "capture frees the GPU mesh before writing")
    assert(shapes.default == nil and calls.deleted == 0 and bake.getStatus(playerPosition, true) == "baking")
    assert(not bake.isBusy(playerPosition, false), "bake status respects the loading gate")
    bake.update(0, playerPosition, true)
    assert(files[path] and shapes.default == nil and calls.deleted == 0, "write has its own tick")
    assert(bake.isBusy(playerPosition, true), "bake remains busy until the result is published")
    bake.update(0, playerPosition, true)
    assert(shapes.default == path and files[path], "missing baked DAE: " .. path)
    assert(calls.captured == 1 and calls.freed == 1 and calls.deleted == 1
        and extensions.MPVehicleGE.onVehicleSpawned == originalHook)
    assert(not bake.isBusy(playerPosition, true))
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

local heights = { 0.123456, 0.123462, 0.25 }
local parts = { { "traffic_wheels", "rubber", 1, 2, 3 } }
dae = runBake(heights, parts, catalog, configPath)
assert(dae:find('count="9">1.00000 0.00000 0.00000 2.00000 0.00000 0.00001 3.00000 0.00000 0.12654</float_array>', 1, true),
    "positions retain five decimal places and Z uses the unrounded tyre anchor")

local reused, reuseCalls = setupBake(heights, parts, catalog)
files[configPath] = dae
for _ = 1, 4 do bake.update(1, playerPosition, true) end
assert(reused[1] == configPath and reused.default == configPath and reuseCalls.captured == 0)

for _, invalid in ipairs({ "", dae:sub(1, -11), "garbage</COLLADA>" }) do
    local repaired, repairCalls = setupBake(heights, parts, catalog)
    files[configPath] = invalid
    bake.update(0, playerPosition, true)
    assert(next(repaired) == nil, "invalid cache must not be published")
    for _ = 1, 8 do bake.update(1, playerPosition, true) end
    assert(repaired[1] == configPath and files[configPath] == dae and repairCalls.captured == 1)
    assert(not bake.isBusy(playerPosition, true), "repaired cache must not be baked again")
end

local unreadable, unreadableCalls = setupBake(heights, parts, catalog)
files[configPath] = dae
io.open = nil
bake.update(0, playerPosition, true)
io.open = openCache
assert(next(unreadable) == nil, "an unavailable reader must not publish an unchecked cache")
for _ = 1, 8 do bake.update(1, playerPosition, true) end
assert(unreadable[1] == configPath and unreadableCalls.captured == 1)

local failed, failedCalls = setupBake(heights, parts, {})
files[fallbackPath] = "<COLLADA>"
local originalWrite = writeFile
writeFile = function(path) files[path] = "<COLLADA>" end
for _ = 1, 40 do
    bake.update(2, playerPosition, true)
    assert(next(failed) == nil, "invalid fallback or incomplete write must not be published")
end
writeFile = originalWrite
assert(failedCalls.captured == 5 and failedCalls.deleted == 5 and not bake.isBusy(playerPosition, true),
    "persistent write corruption must exhaust retries and release the source")
assert(extensions.MPVehicleGE.onVehicleSpawned == originalHook)

dae = runBake({ -0.25, 0.5, 0.75 }, { { "body", "traffic_paint", 1, 2, 3 } }, {}, fallbackPath)
assertZRange(dae, "traffic_paint", 0, 1)
bake.setCatalog(catalog)
bake.update(0, nil, false)
local cached = bake.update(0, nil, false)
assert(cached.default == fallbackPath and cached[1] == nil, "v7 fallback cache is reused")

local customPath = directory .. "agent.traffic_eu2_am5panda_base_v7.dae"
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

local paintName, glossName = "am5eunew1", "am5eunew1_bjgt_gloss"
local paint = { version = "1.5", instanceDiffuse = "1", roughnessFactor = "1", clearCoatFactor = "1",
    clearCoatRoughnessFactor = "1", metallicFactor = "1", dynamicCubemap = "1", mapTo = paintName,
    baseColorFactor = "0.8 0.7 0.6 1", baseColorMap = "/test/paint.color.png",
    colorPaletteMap = "/test/palette.color.png", colorPaletteMapUseUV = "1", opacityMap = "/test/mask.data.png" }
local function mockPaint(name, fields)
    materialObjects[name] = {
        getField = function(_, key) return fields[key] end,
        setField = function() error("must not edit shared paint") end,
    }
end
mockPaint(paintName, paint)
mockPaint("traffic_paint", { version = "1.5", instanceDiffuse = "true", roughnessFactor = "1",
    clearCoatFactor = "1", clearCoatRoughnessFactor = "0.062" })
mockPaint("mapped_paint", { version = "1.5", instanceDiffuse = "1", roughnessFactor = "1",
    clearCoatRoughnessFactor = "1", roughnessMap = "/test/roughness.data.png" })
mockPaint("matte_trim", { version = "1.5", instanceDiffuse = "0", roughnessFactor = "1",
    clearCoatRoughnessFactor = "1" })
local glossDae = runBake(heights, {
    { "body", paintName, 1, 2, 3 },
    { "mirror", paintName, 1, 2, 3 },
    { "body", "traffic_paint", 1, 2, 3 },
    { "body", "mapped_paint", 1, 2, 3 },
    { "body", "matte_trim", 1, 2, 3 },
}, customCatalog, customPath)
local clone = assert(materialObjects[glossName])
local overrides = { clearCoatFactor = "1", clearCoatRoughnessFactor = "0.05", metallicFactor = "0.4",
    roughnessFactor = "0.35", dynamicCubemap = "0", mapTo = glossName }
for key, value in pairs(paint) do assert(clone.fields[key] == (overrides[key] or value), key) end
assert(cloneCreates == 1, "only untextured matte paint with instance color should be cloned")
assert(paint.roughnessFactor == "1" and paint.clearCoatRoughnessFactor == "1"
    and paint.metallicFactor == "1" and paint.dynamicCubemap == "1" and paint.mapTo == paintName)
assert(glossDae:sub(1, 256):match("^<%?xml.-%?><COLLADA[%s>]"))
assert(glossDae:sub(-64):match("</COLLADA>$") and not glossDae:find("[\r\n]"))
assert(select(2, glossDae:gsub('<material id="' .. glossName .. '"', "")) == 1)
local geometryMaterials, glossLevels = {}, {}
for geometry in glossDae:gmatch("<geometry .-</geometry>") do
    geometryMaterials[geometry:match('<geometry id="([^"]+)"')] = geometry:match('<triangles material="([^"]+)"')
end
for node in glossDae:gmatch('<node id="ghost%d+_L%d+"[^>]+>.-</node>') do
    local lod = node:match('<node id="ghost%d+_L(%d+)"')
    local geometry = node:match('<instance_geometry url="#([^"]+)"')
    local symbol, target = node:match('<instance_material symbol="([^"]+)" target="#([^"]+)"')
    assert(symbol == target and geometryMaterials[geometry] == target, "triangle and node bindings must agree")
    if target == paintName or target == glossName then
        local expected = lod == "18" and paintName or glossName
        assert(target == expected, "wrong finish at L" .. lod)
        glossLevels[lod] = geometry
    end
end
assert(glossLevels["110"] and glossLevels["45"] and glossLevels["18"]
    and glossLevels["45"] ~= glossLevels["18"], "L18 must have its own matte geometry")

for _, entry in ipairs({ { customCatalog, customPath }, { {}, fallbackPath } }) do
    bake.reset()
    materialObjects[glossName] = nil -- Simulate a new game session with the on-disk cache still present.
    local restored, restoredCalls = setupBake(heights, parts, entry[1])
    files[entry[2]] = glossDae
    local previousCreates = cloneCreates
    beforeRegister = function(name)
        assert(name == glossName and next(restored) == nil, "restore before publishing a cached shape")
    end
    bake.update(0, nil, false)
    beforeRegister = nil
    local restoredClone = assert(materialObjects[glossName])
    assert(restored.default == entry[2] and restoredCalls.captured == 0 and cloneCreates == previousCreates + 1)
    bake.reset()
    local reusedGloss = bake.setCatalog(entry[1])
    bake.update(0, nil, false)
    assert(reusedGloss.default == entry[2] and materialObjects[glossName] == restoredClone
        and cloneCreates == previousCreates + 1, "reset must reuse the live clone")
end

local mixedCatalog = { catalog[1], customCatalog[1], { model = "simple_traffic", config = "other" } }
local otherPath = directory .. "simple.traffic_other_v7.dae"
local materialLoads = {}
FS.findFiles = function(_, path) return { path .. "main.materials.json" } end
loadJsonMaterialsFile = function(path) materialLoads[#materialLoads + 1] = path end

bake.reset()
local mixed, calls = setupBake(heights, parts, mixedCatalog)
files[customPath], files[otherPath] = dae, dae
bake.update(0, playerPosition, true)
assert(#checkedPaths == 1 and checkedPaths[1] == configPath and #materialLoads == 1 and mixed.default == nil)
bake.update(0, playerPosition, true)
assert(#checkedPaths == 2 and checkedPaths[2] == customPath and #materialLoads == 2 and mixed.default == customPath)
bake.update(0, playerPosition, true)
assert(#checkedPaths == 3 and checkedPaths[3] == otherPath and #materialLoads == 2)
assert(mixed[2] == customPath and mixed[3] == otherPath and calls.captured == 0)

local function replaceWithEmptyCatalog() bake.setCatalog({}) end
for _, cancel in ipairs({ replaceWithEmptyCatalog, bake.reset }) do
    local preparing, prepareCalls = setupBake(heights, parts, mixedCatalog)
    bake.update(0, playerPosition, true)
    assert(#checkedPaths == 1 and bake.isBusy(playerPosition, true))
    cancel()
    assert(not bake.isBusy(playerPosition, true))
    bake.update(0, nil, false)
    assert(checkedPaths[2] ~= customPath and prepareCalls.captured == 0 and prepareCalls.deleted == 0)
    assert(next(preparing) == nil and extensions.MPVehicleGE.onVehicleSpawned == originalHook)

    local captured, captureCalls = setupBake(heights, parts, catalog)
    bake.update(0, playerPosition, true)
    bake.update(0, playerPosition, true)
    bake.update(1, playerPosition, true)
    assert(captureCalls.freed == 1 and not files[configPath] and bake.isBusy(playerPosition, true))
    assert(extensions.MPVehicleGE.onVehicleSpawned ~= originalHook)
    cancel()
    cancel()
    bake.update(0, nil, false)
    assert(not files[configPath] and next(captured) == nil)
    assert(captureCalls.captured == 1 and captureCalls.freed == 1 and captureCalls.deleted == 1)
    assert(extensions.MPVehicleGE.onVehicleSpawned == originalHook and not bake.isBusy(nil, true))
end
io.open = originalOpen
