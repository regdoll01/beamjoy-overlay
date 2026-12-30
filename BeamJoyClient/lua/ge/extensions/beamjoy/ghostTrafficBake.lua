-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local TEMP_NAME = "BJGhostTrafficBakeSource"
local DIRECTORY = "/settings/beamjoy/ghostTraffic"
local CACHE_SUFFIX = "_v7.dae"
local DEFAULT_CATALOG = { { model = "simple_traffic", config = "vivace_base" } }
local IDENTITY = "<matrix>1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1</matrix>"
local LOD_SIZES = { 110, 45, 18 }
local SKIP_MESH = { "underbody", "suspension", "_dmg", "caliper", "disc", "engine", "exhaust", "driveshaft",
    "radiator", "fueltank", "subframe", "character", "driver", "passenger" }
local SKIP_MAT = { "invisible", "_dmg", "licenseplate" }
local NEAR_ONLY_MESH = { "interior", "seat", "dash", "steer" }
local FAR_KEEP_MAT = { "paint", "glass", "wheel", "main", "cargobox", ".skin.", "tire" }
local FAR_SKIP_MESH = { "light", "mirror", "badge", "licenseplate", "hubcap", "grille", "wiper", "antenna", "frame" }
local FAR_SKIP_MAT = { "badge", "decal", "logo", "emblem", "indicator", "light", "mirror", "underbody", "licenseplate",
    "chrome", "raceparts_light" }
local TINY_KEEP_MAT = { "paint", "glass", "wheel", "cargobox", ".skin.", "tire" }
local WHEEL_MESH = { "tire", "tyre", "wheel" }
local NOT_WHEEL_MESH = { "spare" }
local WHEEL_MAT = { "tire", "tyre", "wheel" }
local vehicle, elapsed, catalog
local shapes, queue, loadedModels = {}, nil, {}
local prepareIndex, pendingWrite, pendingFinish
local retryAt, retryClock, attempts, cursor = 0, 0, 0, 1
local catalogDefaultReady, fallbackQueued = false, false
local MAX_ATTEMPTS, RETRY_COOLDOWN = 5, 2
local ffi, restoreSpawnHook
local GLOSS_SUFFIX = "_bjgt_gloss"
local MATERIAL_HEADER_LIMIT = 64 * 1024
local MATERIAL_LIBRARY_END = "</library_materials>"
local GLOSS_FACTORS = { clearCoatFactor = "1", clearCoatRoughnessFactor = "0.05",
    metallicFactor = "0.4", roughnessFactor = "0.35" }
local FINISH_MAPS = { "roughnessMap", "metallicMap", "clearCoatMap", "clearCoatRoughnessMap", "emissiveMap" }
local MATERIAL_FIELDS = { "version", "activeLayers", "alphaTest", "alphaRef", "doubleSided",
    "translucent", "translucentBlendOp", "translucentZWrite", "castShadows" }
local LAYER_FIELDS = { "instanceDiffuse", "diffuseColor", "colorMap", "baseColorFactor", "opacityFactor",
    "paletteBaseColor", "paletteMetallic", "paletteRoughness", "paletteClearCoat", "paletteClearCoatRoughness",
    "emissiveFactor", "emissiveIntensity", "detailScale", "normalMapStrength", "detailNormalMapStrength" }
local TEXTURE_FIELDS = { "baseColorMap", "colorPaletteMap", "opacityMap", "normalMap", "ambientOcclusionMap",
    "emissiveMap", "roughnessMap", "metallicMap", "clearCoatMap", "clearCoatRoughnessMap",
    "detailMap", "detailNormalMap", "opacityDetailMap" }

local function fieldEnabled(material, name)
    local value = tostring(material:getField(name, 0)):lower()
    return value == "true" or tonumber(value) == 1
end

local function isMattePaint(material)
    if tonumber(material:getField("version", 0)) ~= 1.5
        or (tonumber(material:getField("activeLayers", 0)) or 1) > 1
        or not fieldEnabled(material, "instanceDiffuse")
        or fieldEnabled(material, "translucent") or fieldEnabled(material, "alphaTest") then
        return false
    end
    local roughness = tonumber(material:getField("roughnessFactor", 0)) or 0
    local coated = (tonumber(material:getField("clearCoatFactor", 0)) or 0) > 0
    local coatRoughness = tonumber(material:getField("clearCoatRoughnessFactor", 0)) or 0
    if (coated and coatRoughness < 0.9) or (not coated and roughness < 0.9) then return false end
    for _, name in ipairs(FINISH_MAPS) do
        local path = material:getField(name, 0)
        if path and path ~= "" then return false end
    end
    return true
end

local function restoreGlossy(name, cached)
    if not scenetree or not scenetree.findObject then return end
    local cloneName = name .. GLOSS_SUFFIX
    if scenetree.findObject(cloneName) then return cloneName end
    local source = scenetree.findObject(name)
    if source and not isMattePaint(source) then return nil, true end
    if (not source and not cached) or type(createObject) ~= "function" then return end
    local clone = createObject("Material")
    if not clone then return end
    if source then
        local function copyField(key)
            local value = source:getField(key, 0)
            if value ~= nil and value ~= "" then clone:setField(key, 0, tostring(value)) end
        end
        for _, key in ipairs(MATERIAL_FIELDS) do copyField(key) end
        for _, key in ipairs(LAYER_FIELDS) do copyField(key) end
        for _, key in ipairs(TEXTURE_FIELDS) do
            copyField(key)
            copyField(key .. "UseUV")
        end
    else
        -- A shared vehicle material may be unavailable until a real vehicle loads it.
        clone:setField("version", 0, "1.5")
        clone:setField("instanceDiffuse", 0, "1")
        clone:setField("baseColorFactor", 0, "1 1 1 1")
    end
    for key, value in pairs(GLOSS_FACTORS) do clone:setField(key, 0, value) end
    clone:setField("dynamicCubemap", 0, "0")
    clone:setField("mapTo", 0, cloneName)
    if clone:registerObject(cloneName) ~= false then return cloneName end
    clone:delete()
end

local function restoreCacheMaterials(path)
    local opened, file = pcall(io.open, path, "rb")
    if not opened or not file then return false end
    local restored, ready, rebuild = pcall(function()
        -- Only scan through the material library, before the large mesh arrays.
        local chunks, overlap = {}, ""
        for _ = 1, MATERIAL_HEADER_LIMIT / 256 do
            local chunk = file:read(256)
            if not chunk or chunk == "" then
                local incomplete = table.concat(chunks):find("<library_materials>", 1, true) ~= nil
                return not incomplete, incomplete
            end
            chunks[#chunks + 1] = chunk
            local window = overlap .. chunk
            if window:find(MATERIAL_LIBRARY_END, 1, true) then
                local header = table.concat(chunks)
                local library = header:match("<library_materials>(.-)</library_materials>")
                if not library then return false, true end
                local legacyHeader = header:find("<library_effects>", 1, true)
                legacyHeader = legacyHeader and legacyHeader < header:find("<library_materials>", 1, true)
                for id, effect in library:gmatch('<material id="([%w_.%-]+)"[^>]*><instance_effect url="#([^"]+)"') do
                    local name = id:match("^(.+)" .. GLOSS_SUFFIX .. "$")
                    if name and (legacyHeader or effect:match("^effect%-gloss%d+$")) then
                        local clone, stale = restoreGlossy(name, true)
                        if not clone then return false, stale end
                    end
                end
                return true
            end
            overlap = window:sub(2 - #MATERIAL_LIBRARY_END)
        end
        return false
    end)
    pcall(function() file:close() end)
    return restored and ready, rebuild
end

local function matches(value, patterns)
    for _, pattern in ipairs(patterns) do
        if value:find(pattern, 1, true) then return true end
    end
    return false
end

local function lastLOD(mesh, material)
    if matches(mesh, NEAR_ONLY_MESH) or matches(mesh, FAR_SKIP_MESH) then return 1 end
    if matches(material, FAR_KEEP_MAT) then
        return matches(material, TINY_KEEP_MAT) and 3 or 2
    end
    if matches(material, FAR_SKIP_MAT) then return 1 end
    return 3
end

local function source(id, axis, values, width, names)
    local params = {}
    for _, name in ipairs(names) do
        params[#params + 1] = string.format('<param name="%s" type="float"/>', name)
    end
    local stem = id .. axis
    return string.format(
        '<source id="%s"><float_array id="%s-a" count="%d">%s</float_array>' ..
        '<technique_common><accessor source="#%s-a" count="%d" stride="%d">%s</accessor></technique_common></source>',
        stem, stem, #values, table.concat(values, " "), stem, #values / width, width, table.concat(params))
end

local function collada(groups)
    local materials, effects, geometries, nodes = {}, {}, {}, {}
    local materialNames = {}
    for material in pairs(groups) do materialNames[#materialNames + 1] = material end
    table.sort(materialNames)
    local function declareMaterial(material, glossy)
        local effectId = (glossy and "effect-gloss" or "effect") .. (#effects + 1)
        materials[#materials + 1] = string.format(
            '<material id="%s" name="%s"><instance_effect url="#%s"/></material>', material, material, effectId)
        effects[#effects + 1] = string.format('<effect id="%s"><profile_COMMON><technique sid="common">' ..
            '<lambert/></technique></profile_COMMON></effect>', effectId)
    end
    local function addGeometry(id, mesh, material)
        geometries[#geometries + 1] = table.concat({
            string.format('<geometry id="%s-g"><mesh>', id),
            source(id, "p", mesh.positions, 3, { "X", "Y", "Z" }),
            source(id, "n", mesh.normals, 3, { "X", "Y", "Z" }),
            source(id, "t", mesh.uvs, 2, { "S", "T" }),
            string.format('<vertices id="%s-v"><input semantic="POSITION" source="#%sp"/></vertices>', id, id),
            string.format('<triangles material="%s" count="%d">', material, #mesh.indices / 3),
            string.format('<input semantic="VERTEX" source="#%s-v" offset="0"/>', id),
            string.format('<input semantic="NORMAL" source="#%sn" offset="0"/>', id),
            string.format('<input semantic="TEXCOORD" source="#%st" offset="0" set="0"/>', id),
            '<p>', table.concat(mesh.indices, " "), '</p></triangles></mesh></geometry>',
        })
    end
    local number = 0
    for _, material in ipairs(materialNames) do
        declareMaterial(material)
        -- Fresh bakes register the material while choosing the mesh bindings.
        local glossy
        if not groups[material .. GLOSS_SUFFIX] then glossy = restoreGlossy(material) end
        if glossy then declareMaterial(glossy, true) end
        for lod = 1, #LOD_SIZES do
            local mesh = groups[material][lod]
            if mesh and #mesh.indices > 0 then
                number = number + 1
                local id = "ghost" .. number
                addGeometry(id, mesh, glossy or material)
                if glossy and lod == 3 then addGeometry(id .. "-far", mesh, material) end
                for level = 1, lod do
                    local far = glossy and level == 3
                    local geometry = far and id .. "-far" or id
                    local target = not far and glossy or material
                    local name = id .. "_L" .. LOD_SIZES[level]
                    nodes[#nodes + 1] = string.format('<node id="%s" name="%s" type="NODE">%s' ..
                        '<instance_geometry url="#%s-g"><bind_material><technique_common>' ..
                        '<instance_material symbol="%s" target="#%s">' ..
                        '<bind_vertex_input semantic="UVMap" input_semantic="TEXCOORD" input_set="0"/>' ..
                        '</instance_material></technique_common></bind_material></instance_geometry></node>',
                        name, name, IDENTITY, geometry, target, target)
                end
            end
        end
    end
    if number == 0 then return nil end
    return table.concat({
        '<?xml version="1.0" encoding="UTF-8"?><COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">',
        '<asset><unit name="meter" meter="1"/><up_axis>Z_UP</up_axis></asset>',
        '<library_materials>', table.concat(materials), '</library_materials>',
        '<library_effects>', table.concat(effects), '</library_effects>',
        '<library_geometries>', table.concat(geometries), '</library_geometries>',
        '<library_visual_scenes><visual_scene id="Scene" name="Scene"><node id="base00" name="base00" type="NODE">', IDENTITY,
        '<node id="start01" name="start01" type="NODE">', IDENTITY, table.concat(nodes), '</node>',
        '<node id="nulldetail4" name="nulldetail4" type="NODE">', IDENTITY,
        '</node></node></visual_scene></library_visual_scenes>',
        '<scene><instance_visual_scene url="#Scene"/></scene></COLLADA>',
    })
end

local function append(array, ...)
    for i = 1, select("#", ...) do array[#array + 1] = string.format("%.5f", select(i, ...)) end
end

local function meshName(mesh)
    local ok, name = pcall(function() return mesh.meshName end)
    if not ok then return "" end
    if name == nil then return "" end
    return (type(name) == "string" and name or ffi.string(name)):lower()
end

local function capture(mesh, veh)
    local groups = {}
    local names = veh:getMaterialNames()
    local forward, up = veh:getDirectionVector():normalized(), veh:getDirectionVectorUp():normalized()
    local right = forward:cross(up):normalized()
    up = right:cross(forward):normalized()
    local bottom, tyreBottom = math.huge, math.huge
    local function readBuffers(gpu, pos, normal, uv, indices)
        gpu:verticesGet(pos)
        gpu:normalsGet(normal)
        gpu:uv1Get(uv)
        gpu:indicesGet(indices)
    end
    local function addGeometry(gpu, submeshes, transform, offset)
        local count = gpu.verticesCount
        if count == 0 or gpu.normalsCount < count or gpu.uv1Count < count then return end
        local positions = ffi.new("float[?]", count * 3)
        local normals = ffi.new("float[?]", gpu.normalsCount * 3)
        local uvs = ffi.new("float[?]", gpu.uv1Count * 2)
        local indices = ffi.new("unsigned int[?]", gpu.indicesCount)
        readBuffers(gpu, positions, normals, uvs, indices)
        for _, submesh in ipairs(submeshes) do
            local name = meshName(submesh)
            local isWheel = matches(name, WHEEL_MESH) and not matches(name, NOT_WHEEL_MESH)
            local primitives = ffi.new("gpuPrimitive_t[?]", submesh.primitivesCount)
            submesh:primitivesGet(primitives)
            for i = 0, submesh.primitivesCount - 1 do
                local primitive = primitives[i]
                local material = names[primitive.materialId + 1]
                local materialLower = material and material:lower()
                if primitive.indexCount ~= 0 and material and material:match("^[%w_.%-]+$")
                    and not matches(materialLower, SKIP_MAT) then
                    local isTyre = isWheel or matches(materialLower, WHEEL_MAT)
                    local lod = lastLOD(name, materialLower)
                    local byLOD = groups[material] or {}
                    local output = byLOD[lod] or { positions = {}, normals = {}, uvs = {}, indices = {} }
                    byLOD[lod], groups[material] = output, byLOD
                    local remap = {}
                    if primitive.startIndex < 0 or primitive.indexCount < 0
                        or primitive.startIndex + primitive.indexCount > gpu.indicesCount then
                        error("invalid GPU index range")
                    end
                    for index = primitive.startIndex, primitive.startIndex + primitive.indexCount - 1 do
                        local vid = indices[index]
                        if vid >= count then error("invalid GPU mesh index") end
                        if not remap[vid] then
                            local p = vec3(positions[3 * vid], positions[3 * vid + 1], positions[3 * vid + 2])
                            local n = vec3(normals[3 * vid], normals[3 * vid + 1], normals[3 * vid + 2])
                            if transform then
                                p, n = transform * p + offset, transform * n
                            else
                                p = vec3(p.x, -p.z, p.y)
                            end
                            remap[vid] = #output.positions / 3
                            local z = p:dot(up)
                            bottom = math.min(bottom, z)
                            if isTyre and z < tyreBottom then tyreBottom = z end
                            append(output.positions, p:dot(right), p:dot(forward))
                            output.positions[#output.positions + 1] = z
                            append(output.normals, n:dot(right), n:dot(forward), n:dot(up))
                            append(output.uvs, uvs[2 * vid], 1 - uvs[2 * vid + 1])
                        end
                        output.indices[#output.indices + 1] = remap[vid]
                    end
                end
            end
        end
    end
    local flex = {}
    for i = 0, mesh.flexmeshesCount - 1 do
        local submesh = mesh:flexmeshes(i)
        if not matches(meshName(submesh), SKIP_MESH) then flex[#flex + 1] = submesh end
    end
    addGeometry(mesh, flex)
    for i = 0, mesh.propmeshesCount - 1 do
        local prop = mesh:propmeshes(i)
        if not matches(meshName(prop), SKIP_MESH) then
            local q = prop.rotation
            addGeometry(prop, { prop }, quat(q.x, q.y, q.z, q.w), vec3(prop.position.x, prop.position.y, prop.position.z))
        end
    end
    local anchor = tyreBottom < math.huge and tyreBottom or bottom
    if anchor == math.huge or anchor == -math.huge or anchor ~= anchor then anchor = 0 end
    for _, meshes in pairs(groups) do
        for _, output in pairs(meshes) do
            for i = 3, #output.positions, 3 do
                output.positions[i] = string.format("%.5f", output.positions[i] - anchor)
            end
        end
    end
    return groups
end

local function removeSource()
    local source, restore = vehicle, restoreSpawnHook
    vehicle, restoreSpawnHook = nil, nil
    pendingWrite, pendingFinish = nil, nil
    local restored, restoreError = true, nil
    if restore then
        restored, restoreError = pcall(restore)
    end
    local deleted, deleteError = true, nil
    if source then
        deleted, deleteError = pcall(function() source:delete() end)
    end
    if log then
        if not restored then log("E", "BeamJoy Ghost Traffic", tostring(restoreError)) end
        if not deleted then log("E", "BeamJoy Ghost Traffic", tostring(deleteError)) end
    end
    if not restored then return false, restoreError end
    return deleted, deleteError
end

local function spawnSource(entry, pos)
    local mp = extensions.MPVehicleGE
    if not mp or type(mp.onVehicleSpawned) ~= "function" then
        if log then log("W", "BeamJoy Ghost Traffic", "Bake deferred: MPVehicleGE is not ready") end
        return
    end
    local path = "/vehicles/" .. entry.model .. "/" .. entry.config .. ".pc"
    local read, config = pcall(jsonReadFile, path)
    if not read or type(config) ~= "table" then
        if log then log("W", "BeamJoy Ghost Traffic", "Invalid bake config " .. path) end
        return
    end
    local original = mp.onVehicleSpawned
    local function localOnly(vid)
        local object = be:getObjectByID(vid)
        if object and object:getName() == TEMP_NAME then return end
        return original(vid)
    end
    -- This source is a single local capture object placed outside the playable map.
    -- Preserve normal BeamMP handling for every other vehicle.
    mp.onVehicleSpawned = localOnly
    restoreSpawnHook = function()
        if mp.onVehicleSpawned == localOnly then mp.onVehicleSpawned = original end
        if extensions.hookUpdate then extensions.hookUpdate("onVehicleSpawned") end
    end
    if extensions.hookUpdate then extensions.hookUpdate("onVehicleSpawned") end
    local ok, spawned = pcall(spawn.spawnVehicle, entry.model, config, vec3(pos.x, pos.y, pos.z - 500),
        quat(0, 0, 0, 1), { autoEnterVehicle = false, vehicleName = TEMP_NAME, cling = false,
            centeredPosition = false, removeWhenNoPositionFound = false })
    if ok and spawned then return spawned end
    if log then log("E", "BeamJoy Ghost Traffic", "Bake failed: spawnVehicle " .. (ok and "returned nil" or tostring(spawned))) end
end

local function readyShape(index, path)
    if index then
        shapes[index] = path
        if not catalogDefaultReady then
            shapes.default, catalogDefaultReady = path, true
        end
    else
        shapes.default = path
    end
end

local function setCatalog(entries)
    removeSource()
    catalog, shapes, queue, prepareIndex = entries, {}, {}, 1
    cursor, attempts, retryAt = 1, 0, 0
    catalogDefaultReady, fallbackQueued = false, false
    return shapes
end

local function loadMaterials(model)
    if loadedModels[model] or not loadJsonMaterialsFile then return end
    for _, path in ipairs(FS:findFiles("/vehicles/" .. model .. "/", "*.materials.json", -1, false, false) or {}) do
        local ok, err = pcall(loadJsonMaterialsFile, path)
        if not ok and log then log("W", "BeamJoy Ghost Traffic", tostring(err)) end
    end
    loadedModels[model] = true
end

local function isValidCache(path, expectedSize)
    if not FS:fileExists(path) or not io or type(io.open) ~= "function" then return false end
    local opened, file = pcall(io.open, path, "rb")
    if not opened or not file then return false end

    local checked, valid = pcall(function()
        local size = file:seek("end")
        if not size or size < #"<COLLADA></COLLADA>" or (expectedSize and size ~= expectedSize) then return false end
        if not file:seek("set", 0) then return false end
        -- The exporter writes a single line. Read only enough to cover the XML declaration and root tag.
        local head = file:read(math.min(256, size))
        if not head or not head:gsub("^%s*<%?xml%s.-%?>", ""):match("^%s*<COLLADA[%s>]") then return false end

        local tailSize = math.min(64, size)
        if not file:seek("set", size - tailSize) then return false end
        local tail = file:read(tailSize)
        return tail and #tail == tailSize and tail:match("</COLLADA>%s*$") ~= nil
    end)
    pcall(function() file:close() end)
    return checked and valid
end

local function useCachedShape(index, path)
    local ready, rebuild = restoreCacheMaterials(path)
    if ready then
        readyShape(index, path)
    elseif not rebuild and log then
        log("W", "BeamJoy Ghost Traffic", "Could not restore cached materials for " .. path)
    end
    -- Broken bindings need a new bake. A temporary restoration failure leaves the cache intact.
    return not rebuild
end

local function prepareQueue()
    local index = prepareIndex
    local entry = catalog[index]
    if entry then
        loadMaterials(entry.model)
        -- Escape the separator inside the model and encode subdirectories in a flat cache.
        local safeModel = entry.model:gsub("_", ".")
        local safeConfig = entry.config:gsub("/", "~")
        local path = DIRECTORY .. "/" .. safeModel .. "_" .. safeConfig .. CACHE_SUFFIX
        if not isValidCache(path) or not useCachedShape(index, path) then
            queue[#queue + 1] = { index = index, entry = entry, path = path }
        end
        prepareIndex = index + 1
        return
    end
    if not catalogDefaultReady then
        local fallbackPath = DIRECTORY .. "/simple.traffic_vivace_base" .. CACHE_SUFFIX
        if isValidCache(fallbackPath) then
            loadMaterials(DEFAULT_CATALOG[1].model)
            fallbackQueued = useCachedShape(nil, fallbackPath)
        end
    end
    prepareIndex = nil
end

local function finishAttempt(item, path)
    local cleaned, err = removeSource()
    if path then readyShape(item.index, path) end
    if path or attempts >= MAX_ATTEMPTS then
        cursor, attempts, retryAt = cursor + 1, 0, retryClock
    else
        retryAt = retryClock + RETRY_COOLDOWN
    end
    if not cleaned then error(err, 0) end
    return shapes
end

local function update(dt, pos, canStart)
    retryClock = retryClock + dt
    if not catalog then setCatalog(DEFAULT_CATALOG) end
    if prepareIndex then
        prepareQueue()
        return shapes
    end
    local item = queue[cursor]
    if not item then
        if shapes.default == nil and not fallbackQueued then
            fallbackQueued = true
            queue[#queue + 1] = { entry = DEFAULT_CATALOG[1],
                path = DIRECTORY .. "/simple.traffic_vivace_base" .. CACHE_SUFFIX }
            item = queue[cursor]
        else
            return shapes
        end
    end
    if pendingFinish ~= nil then
        if not pendingFinish and log then
            log("W", "BeamJoy Ghost Traffic", "Could not bake " .. item.entry.model .. "/" .. item.entry.config)
        end
        return finishAttempt(item, pendingFinish)
    end
    if pendingWrite then
        local groups = pendingWrite
        pendingWrite = nil
        local ok, written = pcall(function()
            local data = collada(groups)
            if not data then return false end
            FS:directoryCreate(DIRECTORY)
            if writeFile(item.path, data) == false then return false end
            return isValidCache(item.path, #data)
        end)
        pendingFinish = ok and written and item.path or false
        return shapes
    end
    if not vehicle then
        if not canStart or not pos or retryClock < retryAt or not GPUMesh or not GPUMesh.bng_getGPUMesh then
            return shapes
        end
        ffi = require("ffi")
        attempts = attempts + 1
        vehicle, elapsed = spawnSource(item.entry, pos), 0
        if not vehicle then return finishAttempt(item) end
    end
    elapsed = elapsed + dt
    if elapsed < 0.75 then return shapes end
    local mesh
    local ok, groups = pcall(function()
        mesh = GPUMesh.bng_getGPUMesh(vehicle:getID())
        if mesh and mesh.verticesCount ~= 0 then return capture(mesh, vehicle) end
    end)
    if mesh then mesh:free() end
    if not ok then
        pendingFinish = false
        return shapes
    end
    if not groups then
        if elapsed > 5 then return finishAttempt(item) end
        return shapes
    end
    -- Only Lua tables survive the capture frame. The GPU mesh is already freed.
    pendingWrite = groups
    return shapes
end

function M.isBusy(pos, canStart)
    return not not (canStart and (vehicle or (pos and GPUMesh and GPUMesh.bng_getGPUMesh and queue and queue[cursor])))
end

function M.getStatus(pos, canStart)
    if M.isBusy(pos, canStart) then return "baking" end
end

function M.update(dt, pos, canStart)
    local ok, result = pcall(update, dt, pos, canStart)
    if ok then return result end
    -- An exception during a spawn or capture still ends that attempt.
    if vehicle or restoreSpawnHook then pcall(finishAttempt, queue[cursor]) end
    error(result, 0)
end
M.setCatalog = setCatalog
M.reset = function()
    setCatalog(nil)
    loadedModels, retryClock = {}, 0
end
return M
