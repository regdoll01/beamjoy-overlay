-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local MODEL = "simple_traffic"
local TEMP_NAME = "BJGhostTrafficBakeSource"
local DIRECTORY = "/settings/beamjoy/ghostTraffic"
local SHAPE = DIRECTORY .. "/vivace_base_v3.dae"
local CONFIG = "/vehicles/simple_traffic/vivace_base.pc"
local IDENTITY = "<matrix>1 0 0 0 0 1 0 0 0 0 1 0 0 0 0 1</matrix>"
local vehicle, elapsed, attempted, asset
local retryAt, retryClock, attempts = 0, 0, 0
local MAX_ATTEMPTS, RETRY_COOLDOWN = 5, 2
local ffi, restoreSpawnHook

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
    local number = 0
    for material, mesh in pairs(groups) do
        if #mesh.indices > 0 then
            number = number + 1
            local id = "ghost" .. number
            materials[#materials + 1] = string.format(
                '<material id="%s" name="%s"><instance_effect url="#%s-f"/></material>', material, material, id)
            effects[#effects + 1] = string.format('<effect id="%s-f"><profile_COMMON><technique sid="common">' ..
                '<lambert/></technique></profile_COMMON></effect>', id)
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
            nodes[#nodes + 1] = string.format('<node id="%s_L2" name="%s_L2" type="NODE">%s' ..
                '<instance_geometry url="#%s-g"><bind_material><technique_common>' ..
                '<instance_material symbol="%s" target="#%s">' ..
                '<bind_vertex_input semantic="UVMap" input_semantic="TEXCOORD" input_set="0"/>' ..
                '</instance_material></technique_common></bind_material></instance_geometry></node>',
                id, id, IDENTITY, id, material, material)
        end
    end
    if number == 0 then return nil end
    return table.concat({
        '<?xml version="1.0" encoding="UTF-8"?><COLLADA xmlns="http://www.collada.org/2005/11/COLLADASchema" version="1.4.1">',
        '<asset><unit name="meter" meter="1"/><up_axis>Z_UP</up_axis></asset>',
        '<library_effects>', table.concat(effects), '</library_effects>',
        '<library_materials>', table.concat(materials), '</library_materials>',
        '<library_geometries>', table.concat(geometries), '</library_geometries>',
        '<library_visual_scenes><visual_scene id="Scene" name="Scene"><node id="base00" name="base00" type="NODE">', IDENTITY,
        '<node id="start01" name="start01" type="NODE">', IDENTITY, table.concat(nodes), '</node>',
        '<node id="nulldetail1" name="nulldetail1" type="NODE">', IDENTITY,
        '</node></node></visual_scene></library_visual_scenes>',
        '<scene><instance_visual_scene url="#Scene"/></scene></COLLADA>',
    })
end

local function append(array, ...)
    for i = 1, select("#", ...) do array[#array + 1] = string.format("%.5f", select(i, ...)) end
end

local function capture(mesh, veh)
    local groups = {}
    local names = veh:getMaterialNames()
    local forward, up = veh:getDirectionVector():normalized(), veh:getDirectionVectorUp():normalized()
    local right = forward:cross(up):normalized()
    up = right:cross(forward):normalized()
    local bottom = math.huge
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
            local primitives = ffi.new("gpuPrimitive_t[?]", submesh.primitivesCount)
            submesh:primitivesGet(primitives)
            for i = 0, submesh.primitivesCount - 1 do
                local primitive = primitives[i]
                local material = names[primitive.materialId + 1]
                if material and material:match("^[%w_.%-]+$") and not material:match("^licenseplate") then
                    local output = groups[material] or { positions = {}, normals = {}, uvs = {}, indices = {} }
                    groups[material] = output
                    local remap = {}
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
                            append(output.positions, p:dot(right), p:dot(forward), z)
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
        local name = submesh.meshName
        if type(name) ~= "string" then name = ffi.string(name) end
        if not name:find("passenger") and not name:find("driver") then flex[#flex + 1] = submesh end
    end
    addGeometry(mesh, flex)
    for i = 0, mesh.propmeshesCount - 1 do
        local prop = mesh:propmeshes(i)
        local q = prop.rotation
        addGeometry(prop, { prop }, quat(q.x, q.y, q.z, q.w), vec3(prop.position.x, prop.position.y, prop.position.z))
    end
    for _, output in pairs(groups) do
        for i = 3, #output.positions, 3 do
            output.positions[i] = string.format("%.5f", tonumber(output.positions[i]) - bottom)
        end
    end
    return collada(groups)
end

local function removeSource()
    if vehicle then
        vehicle:delete()
        vehicle = nil
    end
    if restoreSpawnHook then
        restoreSpawnHook()
        restoreSpawnHook = nil
    end
end

local function spawnSource(pos)
    local mp = extensions.MPVehicleGE
    if not mp or type(mp.onVehicleSpawned) ~= "function" then
        if log then log("W", "BeamJoy Ghost Traffic", "Bake deferred: MPVehicleGE is not ready") end
        return
    end
    local config = jsonReadFile(CONFIG)
    if type(config) ~= "table" then
        if log then log("E", "BeamJoy Ghost Traffic", "Bake failed: stock vehicle config is missing or invalid") end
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
    if extensions.hookUpdate then extensions.hookUpdate("onVehicleSpawned") end
    restoreSpawnHook = function()
        if mp.onVehicleSpawned == localOnly then mp.onVehicleSpawned = original end
        if extensions.hookUpdate then extensions.hookUpdate("onVehicleSpawned") end
    end
    local ok, spawned = pcall(spawn.spawnVehicle, MODEL, config, vec3(pos.x, pos.y, pos.z - 500),
        quat(0, 0, 0, 1), { autoEnterVehicle = false, vehicleName = TEMP_NAME, cling = false,
            centeredPosition = false, removeWhenNoPositionFound = false })
    if ok and spawned then return spawned end
    if log then log("E", "BeamJoy Ghost Traffic", "Bake failed: spawnVehicle " .. (ok and "returned nil" or tostring(spawned))) end
    removeSource()
end

local function update(dt, pos, canStart)
    retryClock = retryClock + dt
    if asset then return asset end
    if not attempted and FS:fileExists(SHAPE) then
        -- The cached shape can be used before the first stock traffic vehicle spawns.
        if loadJsonMaterialsFile then
            for _, path in ipairs(FS:findFiles("/vehicles/simple_traffic/", "*.materials.json", -1, false, false) or {}) do
                loadJsonMaterialsFile(path)
            end
        end
        asset = SHAPE
        return asset
    end
    if not attempted and canStart and pos and attempts < MAX_ATTEMPTS and retryClock >= retryAt then
        if not GPUMesh or not GPUMesh.bng_getGPUMesh then
            if log then log("W", "BeamJoy Ghost Traffic", "Bake deferred: GPUMesh is not ready") end
            retryAt = retryClock + RETRY_COOLDOWN
            return
        end
        ffi = require("ffi")
        attempts = attempts + 1
        vehicle = spawnSource(pos)
        if not vehicle then retryAt = retryClock + RETRY_COOLDOWN; return end
        attempted, elapsed = true, 0
    end
    if not vehicle then return end
    elapsed = elapsed + dt
    if elapsed < 0.75 then return end
    local okMesh, mesh = pcall(GPUMesh.bng_getGPUMesh, vehicle:getID())
    if not okMesh then removeSource(); return end
    if not mesh or mesh.verticesCount == 0 then
        if mesh then mesh:free() end
        if elapsed > 5 then removeSource() end
        return
    end
    local ok, data = pcall(capture, mesh, vehicle)
    mesh:free()
    removeSource()
    if ok and data then
        FS:directoryCreate(DIRECTORY)
        writeFile(SHAPE, data)
        if FS:fileExists(SHAPE) then asset = SHAPE end
    elseif log then
        log("E", "BeamJoy Ghost Traffic", "Could not bake stock traffic mesh: " .. tostring(data))
    end
    return asset
end

M.update = update
M.reset = function()
    removeSource()
    attempted, asset, retryAt, retryClock, attempts, elapsed = false, nil, 0, 0, 0, nil
end
return M
