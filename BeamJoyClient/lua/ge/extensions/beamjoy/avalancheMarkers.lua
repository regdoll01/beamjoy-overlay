--- Avalanche's in-world finish arch, rendered from the runner's applied runtime route snapshot.
--- Uses real opaque global BeamNG 0.40 motorsport TSStatic assets (art_shapes.zip, all Z_UP,
--- meter=1, textures in content/assets/materials/*.zip) with collisionType="None", decalType="None",
--- canSave=false, plus optional PointLight beacons. Zero track_editor_marker, zero translucent
--- interface materials, zero ProceduralMesh, zero custom Material objects: guaranteed non-collidable
--- even after be:reloadCollision(), zero material leaks, and works on every map.
local M = {
    visible = false,
    activeNamePrefix = nil,
    lastBuildInfo = nil,
}

-- Global opaque PBR assets from art_shapes.zip (verified Z_UP, meter=1, no translucent/alphaTest):
--   s_trusssystem_01:         0.40 x 0.40 x 2.20 m, bottom-center pivot (0,0,0), m_metal_new_01
--   s_trusssystem_03:         0.40 x 0.40 x 0.90 m, bottom-center pivot (0,0,0), m_metal_new_01
--   sign_finish:              0.60 x 0.65 x 0.85 m, z=[-0.288, 0.564], checkpoint_sign (both +/-Y)
--   s_rally_signboard_finish: 0.624 x 0.033 x 2.036 m, z=[-1.129, 0.907], front -Y, m_rally_signboard
--   s_concrete_race_barrier:  3.07 x 0.754 x 1.212 m, z=[0.005, 1.217], long axis X, barrier_01
local SHAPE_TRUSS = "art/shapes/race/rally/rally_assets/s_trusssystem_01.dae"
local SHAPE_TRUSS_SHORT = "art/shapes/race/rally/rally_assets/s_trusssystem_03.dae"
local SHAPE_SIGN_FINISH = "art/shapes/race/sign_finish.dae"
local SHAPE_RALLY_SIGNBOARD = "art/shapes/race/rally/rally_assets/s_rally_signboard_finish.dae"
local SHAPE_BARRIER_RACE = "art/shapes/race/s_concrete_race_barrier.dae"

local USED_SHAPES = {
    SHAPE_TRUSS,
    SHAPE_TRUSS_SHORT,
    SHAPE_SIGN_FINISH,
    SHAPE_RALLY_SIGNBOARD,
    SHAPE_BARRIER_RACE,
}

-- Mesh metric constants (from DAE geometry inspection).
local TRUSS_SIDE = 0.40
local TRUSS_LONG_LEN = 2.20
local TRUSS_SHORT_LEN = 0.90
local SIGN_FINISH_W = 0.60
local SIGN_FINISH_H = 0.852
local SIGN_FINISH_MIN_Z = -0.288
local RALLY_SIGN_MIN_Z = -1.129

-- Gantry engineering dimensions (meters relative to finish surface Z).
local TRUSS_SCALE = 1.60
local PILLAR_SIZE = TRUSS_SIDE * TRUSS_SCALE -- 0.64 m square
local PILLAR_CLEARANCE = 0.80 -- inner edge outside playable finishWidth

local TOWER_SEG1_H = TRUSS_LONG_LEN * TRUSS_SCALE -- 3.52 m
local TOWER_SEG2_H = TRUSS_LONG_LEN * TRUSS_SCALE -- 3.52 m
local TOWER_SEG3_H = TRUSS_SHORT_LEN * TRUSS_SCALE -- 1.44 m
local COLUMN_TOP_Z = TOWER_SEG1_H + TOWER_SEG2_H + TOWER_SEG3_H -- 8.48 m

local LOWER_BEAM_BOTTOM_Z = 5.92 -- >= 5.5 m vehicle clearance
local LOWER_BEAM_CENTER_Z = LOWER_BEAM_BOTTOM_Z + PILLAR_SIZE * 0.5 -- 6.24 m
local LOWER_BEAM_TOP_Z = LOWER_BEAM_BOTTOM_Z + PILLAR_SIZE -- 6.56 m

local UPPER_BEAM_BOTTOM_Z = COLUMN_TOP_Z -- 8.48 m, rests flush on top of towers
local UPPER_BEAM_CENTER_Z = UPPER_BEAM_BOTTOM_Z + PILLAR_SIZE * 0.5 -- 8.80 m
local UPPER_BEAM_TOP_Z = UPPER_BEAM_BOTTOM_Z + PILLAR_SIZE -- 9.12 m

local SIGN_BAY_H = UPPER_BEAM_BOTTOM_Z - LOWER_BEAM_TOP_Z -- 1.92 m
local SIGN_BAY_DEPTH_SCALE = 1.00 -- 0.65 m depth matches 0.64 m truss beam
local SIGN_BAY_TARGET_SLOT = 1.80
local SIGN_BAY_FILL_RATIO = 0.96

local BEAM_TARGET_SEG_LEN = 2.60
local BEACON_LIGHT_Z = UPPER_BEAM_TOP_Z + 0.35

-- Ground shoulder framing offsets (all strictly outside playable finishWidth).
local SHOULDER_LINE_OFFSET = PILLAR_CLEARANCE + PILLAR_SIZE * 0.5 + 0.04 -- 1.16 m
local BARRIER_U_POSITIONS = { 0.0, -7.5, -15.0 }
local RALLY_SIGN_U = -2.6
local RALLY_SIGN_SCALE = 1.60
local SHOULDER_SIGN_U_POSITIONS = { -4.0, -11.2 }
local SHOULDER_SIGN_SCALE = 1.35

local INV_SQRT2 = math.sqrt(0.5)

local activeObjects = {}
local activeSignature = nil

local function finiteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function logWarn(message)
    if type(log) == "function" then
        pcall(log, "W", "BeamJoy Avalanche", "finishMarkers: " .. tostring(message))
    end
end

local function objectAlive(obj)
    if not obj then return false end
    if type(simObjectExists) == "function" then
        local ok, exists = pcall(simObjectExists, obj)
        return ok and exists == true
    end
    return true
end

local function deleteSceneObject(obj)
    if not obj then return end
    pcall(function()
        if objectAlive(obj) and type(obj.delete) == "function" then
            obj:delete()
        end
    end)
end

local function hide()
    for i = #activeObjects, 1, -1 do
        deleteSceneObject(activeObjects[i])
        activeObjects[i] = nil
    end
    activeSignature = nil
    M.visible = false
    M.activeNamePrefix = nil
    M.lastBuildInfo = nil
end

local function sanitizeToken(value, fallback)
    local s = value ~= nil and tostring(value) or ""
    s = s:gsub("[^%w_]", "_")
    if s == "" then return fallback end
    return s:sub(1, 32)
end

local function makeNamePrefix(state, route, cx)
    local session = sanitizeToken(route.sessionId or state.sessionId, "default")
    local offset = state.offsetX ~= nil and sanitizeToken(state.offsetX, "0")
        or sanitizeToken(math.floor(cx + 0.5), "0")
    return string.format("bj_avalanche_finish_%s_%s", session, offset)
end

local function attachToMissionGroup(obj)
    if scenetree and type(scenetree.findObject) == "function" then
        local ok, missionGroup = pcall(scenetree.findObject, "MissionGroup")
        if ok and missionGroup and type(missionGroup.addObject) == "function" then
            pcall(function() missionGroup:addObject(obj) end)
        end
    end
end

--- Quaternion composition helpers relative to the arch yaw quaternion q_yaw = (0, 0, sz, cz).
--- q_yaw rotates local +Y onto track forward (fx, fy) and local +X onto track right (fy, -fx).
--- Torque3D TSStatic:setPosRot applies the conjugate (-qx, -qy, -qz, qw) of a standard
--- right-handed quaternion (verified live in BeamNG 0.40 across North/Straight Up/East/South).
local function partQuat(rotKind, sz, cz)
    if rotKind == "beam_right" then
        -- conj(q_yaw * q_y(+90deg)): maps local +Z onto track right (+X in arch frame).
        return sz * INV_SQRT2, -cz * INV_SQRT2, -sz * INV_SQRT2, cz * INV_SQRT2
    elseif rotKind == "along_track" then
        -- conj(q_yaw * q_z(+90deg)): maps local +X onto track forward (+Y in arch frame).
        return 0, 0, -(cz + sz) * INV_SQRT2, (cz - sz) * INV_SQRT2
    end
    return 0, 0, -sz, cz
end

local function createStaticPart(name, shapeName, x, y, z, qx, qy, qz, qw, sx, sy, sz)
    if type(createObject) ~= "function" then return nil, "createObject_unavailable" end
    local ok, obj = pcall(createObject, "TSStatic")
    if not ok or not obj then return nil, "tsstatic_create_failed" end
    local setupOk, setupErr = pcall(function()
        obj.canSave = false
        obj.scale = vec3(sx, sy, sz)
        if type(obj.setField) == "function" then
            obj:setField("shapeName", 0, shapeName)
            obj:setField("collisionType", 0, "None")
            obj:setField("decalType", 0, "None")
        end
        return true
    end)
    if not setupOk then
        pcall(function()
            if type(obj.delete) == "function" then obj:delete() end
        end)
        return nil, "tsstatic_setup_failed: " .. tostring(setupErr)
    end
    local regOk, regRes = pcall(function() return obj:registerObject(name) end)
    if not regOk or regRes == false or not objectAlive(obj) then
        pcall(function()
            if type(obj.delete) == "function" then obj:delete() end
        end)
        return nil, "tsstatic_register_failed"
    end
    local placed, placeRes = pcall(function()
        if type(obj.setPosRot) == "function" then
            obj:setPosRot(x, y, z, qx, qy, qz, qw)
        elseif type(obj.setPosition) == "function" then
            obj:setPosition(vec3(x, y, z))
        end
        return true
    end)
    if not placed or placeRes == false then
        deleteSceneObject(obj)
        return nil, "tsstatic_place_failed"
    end
    attachToMissionGroup(obj)
    return obj
end

local function createBeaconLight(name, x, y, z)
    if type(createObject) ~= "function" then return nil end
    local ok, light = pcall(createObject, "PointLight")
    if not ok or not light then return nil end
    light.canSave = false
    if type(light.setField) == "function" then
        pcall(function() light:setField("color", 0, "1 0.62 0.22 1") end)
        pcall(function() light:setField("radius", 0, "12") end)
        pcall(function() light:setField("brightness", 0, "1.8") end)
        pcall(function() light:setField("castShadows", 0, "false") end)
    end
    local regOk, regRes = pcall(function() return light:registerObject(name) end)
    if not regOk or regRes == false or not objectAlive(light) then
        pcall(function()
            if type(light.delete) == "function" then light:delete() end
        end)
        return nil
    end
    local placed, placeRes = pcall(function()
        if type(light.setPosition) == "function" then
            return light:setPosition(vec3(x, y, z))
        elseif type(light.setPosRot) == "function" then
            return light:setPosRot(x, y, z, 0, 0, 0, 1)
        end
        return true
    end)
    if not placed or placeRes == false then
        deleteSceneObject(light)
        return nil
    end
    attachToMissionGroup(light)
    return light
end

--- Computes the declarative list of TSStatic descriptors for the finish gantry.
--- Local frame: u along forward (fx, fy), v along right (fy, -fx), w along world +Z.
local function buildArchParts(width)
    local parts = {}
    local function addPart(tag, shape, u, v, w, sx, sy, sz, rotKind)
        parts[#parts + 1] = {
            tag = tag,
            shape = shape,
            u = u,
            v = v,
            w = w,
            sx = sx,
            sy = sy,
            sz = sz,
            rot = rotKind or "yaw",
        }
    end

    local halfWidth = width * 0.5
    local innerEdge = halfWidth + PILLAR_CLEARANCE
    local pillarCenterOffset = innerEdge + PILLAR_SIZE * 0.5
    local pillarCenters = { -pillarCenterOffset, pillarCenterOffset }
    local outerEdge = innerEdge + PILLAR_SIZE

    -- 1. Left & right steel truss towers outside playable finishWidth (clear span > finishWidth).
    for idx, pv in ipairs(pillarCenters) do
        local pTag = idx == 1 and "pl" or "pr"
        addPart(pTag .. "_t1", SHAPE_TRUSS, 0, pv, 0.0,
            TRUSS_SCALE, TRUSS_SCALE, TRUSS_SCALE, "yaw")
        addPart(pTag .. "_t2", SHAPE_TRUSS, 0, pv, TOWER_SEG1_H,
            TRUSS_SCALE, TRUSS_SCALE, TRUSS_SCALE, "yaw")
        addPart(pTag .. "_t3", SHAPE_TRUSS_SHORT, 0, pv, TOWER_SEG1_H + TOWER_SEG2_H,
            TRUSS_SCALE, TRUSS_SCALE, TRUSS_SCALE, "yaw")
    end

    -- 2. Horizontal steel box-gantry beams (lower spans between inner faces; upper caps both towers).
    local function addBeamRow(prefixTag, vStart, span, centerZ)
        local segCount = math.max(1, math.ceil(span / BEAM_TARGET_SEG_LEN))
        local segLen = span / segCount
        local segScaleZ = segLen / TRUSS_LONG_LEN
        for i = 0, segCount - 1 do
            local v0 = vStart + i * segLen
            addPart(prefixTag .. "_" .. i, SHAPE_TRUSS, 0, v0, centerZ,
                TRUSS_SCALE, TRUSS_SCALE, segScaleZ, "beam_right")
        end
    end

    local innerSpan = innerEdge * 2
    addBeamRow("beam_lo", -innerEdge, innerSpan, LOWER_BEAM_CENTER_Z)
    addBeamRow("beam_hi", -outerEdge, outerEdge * 2, UPPER_BEAM_CENTER_Z)

    -- 3. Overhead double-sided checkered finish sign bay seated flush between lower & upper beams.
    local signCount = math.max(4, math.floor(innerSpan / SIGN_BAY_TARGET_SLOT))
    local slotW = innerSpan / signCount
    local signW = slotW * SIGN_BAY_FILL_RATIO
    local signScaleX = signW / SIGN_FINISH_W
    local signScaleZ = SIGN_BAY_H / SIGN_FINISH_H
    local signOriginZ = LOWER_BEAM_TOP_Z - SIGN_FINISH_MIN_Z * signScaleZ
    for i = 0, signCount - 1 do
        local vCenter = -innerEdge + (i + 0.5) * slotW
        addPart("sign_bay_" .. i, SHAPE_SIGN_FINISH, 0, vCenter, signOriginZ,
            signScaleX, SIGN_BAY_DEPTH_SCALE, signScaleZ, "yaw")
    end

    -- 4. Ground shoulder framing strictly outside finishWidth (barriers, rally finish boards, A-frames).
    local rallyOriginZ = -RALLY_SIGN_MIN_Z * RALLY_SIGN_SCALE
    local shoulderSignOriginZ = -SIGN_FINISH_MIN_Z * SHOULDER_SIGN_SCALE
    for sIdx, side in ipairs({ -1, 1 }) do
        local v = side * (halfWidth + SHOULDER_LINE_OFFSET)
        local sTag = sIdx == 1 and "l" or "r"

        for bIdx, bu in ipairs(BARRIER_U_POSITIONS) do
            addPart(string.format("bar_%s_%d", sTag, bIdx), SHAPE_BARRIER_RACE, bu, v, 0.0,
                1.0, 1.0, 1.0, "along_track")
        end

        addPart("rsign_" .. sTag, SHAPE_RALLY_SIGNBOARD, RALLY_SIGN_U, v, rallyOriginZ,
            RALLY_SIGN_SCALE, RALLY_SIGN_SCALE, RALLY_SIGN_SCALE, "yaw")

        for aIdx, au in ipairs(SHOULDER_SIGN_U_POSITIONS) do
            addPart(string.format("asgn_%s_%d", sTag, aIdx), SHAPE_SIGN_FINISH, au, v, shoulderSignOriginZ,
                SHOULDER_SIGN_SCALE, SHOULDER_SIGN_SCALE, SHOULDER_SIGN_SCALE, "yaw")
        end
    end

    return parts, pillarCenters, innerEdge, signCount
end

local function buildFinishGate(state, route)
    local p, f = route.finish, route.forward
    local width = tonumber(route.finishWidth)
    local fx, fy = tonumber(f.x), tonumber(f.y)
    local cx, cy, cz = tonumber(p.x), tonumber(p.y), tonumber(p.z)
    if not width or width <= 0 or not finiteNumber(width)
        or not finiteNumber(fx) or not finiteNumber(fy)
        or not finiteNumber(cx) or not finiteNumber(cy) or not finiteNumber(cz) then
        return false
    end
    local flen = math.sqrt(fx * fx + fy * fy)
    if flen < 0.001 then return false end
    fx, fy = fx / flen, fy / flen

    local prefix = makeNamePrefix(state, route, cx)
    local signature = string.format("%s|%.3f|%.3f|%.3f|%.5f|%.5f|%.3f",
        prefix, cx, cy, cz, fx, fy, width)
    if activeSignature == signature and #activeObjects > 0 and objectAlive(activeObjects[1]) then
        return true
    end

    hide()

    local rx, ry = fy, -fx
    -- Rotate local +Y (0,1) onto forward (fx, fy): angle = atan2(-fx, fy) around +Z.
    local yaw = math.atan2(-fx, fy)
    local szYaw, czYaw = math.sin(yaw * 0.5), math.cos(yaw * 0.5)

    local parts, pillarCenters, innerEdge, signCount = buildArchParts(width)
    for _, part in ipairs(parts) do
        local wx = cx + fx * part.u + rx * part.v
        local wy = cy + fy * part.u + ry * part.v
        local wz = cz + part.w
        local qx, qy, qz, qw = partQuat(part.rot, szYaw, czYaw)
        local obj, err = createStaticPart(prefix .. "_" .. part.tag, part.shape,
            wx, wy, wz, qx, qy, qz, qw, part.sx, part.sy, part.sz)
        if not obj then
            hide()
            logWarn(err or "static part creation failed")
            return false
        end
        activeObjects[#activeObjects + 1] = obj
    end

    local lightNames = { prefix .. "_light_l", prefix .. "_light_r" }
    for idx, pv in ipairs(pillarCenters) do
        local light = createBeaconLight(lightNames[idx], cx + rx * pv, cy + ry * pv, cz + BEACON_LIGHT_Z)
        if light then
            activeObjects[#activeObjects + 1] = light
        end
    end

    activeSignature = signature
    M.visible = true
    M.activeNamePrefix = prefix
    M.lastBuildInfo = {
        prefix = prefix,
        center = { x = cx, y = cy, z = cz },
        forward = { x = fx, y = fy },
        right = { x = rx, y = ry },
        yaw = yaw,
        shape = SHAPE_TRUSS,
        shapes = USED_SHAPES,
        width = width,
        clearSpan = innerEdge * 2,
        bannerClearance = LOWER_BEAM_BOTTOM_Z,
        bannerTop = UPPER_BEAM_TOP_Z,
        towerHeight = COLUMN_TOP_Z,
        overheadSignCount = signCount,
        partCount = #parts,
        objectCount = #activeObjects,
        pillarCenters = pillarCenters,
    }
    return true
end

local function onBJAvalancheState(state)
    local route = type(state) == "table" and state.runtimeRoute or nil
    if not route or type(route.finish) ~= "table" or type(route.forward) ~= "table" then
        hide()
        return
    end
    local ok, built = pcall(buildFinishGate, state, route)
    if not ok then
        hide()
        logWarn("unexpected error: " .. tostring(built))
    elseif built == false then
        hide()
    end
end

M.onInit = function() end
M.onBJAvalancheState = onBJAvalancheState
M.onServerLeave = hide
M.onClientEndMission = hide
M.onExtensionUnloaded = hide
M.clear = hide
M.buildArchParts = buildArchParts
return M
