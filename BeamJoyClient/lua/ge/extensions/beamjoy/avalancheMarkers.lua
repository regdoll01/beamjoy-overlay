--- Avalanche's in-world finish arch, rendered from the runner's applied runtime route snapshot.
--- Uses native TSStatic instances (collisionType="None", decalType="None", canSave=false)
--- plus optional PointLight beacons. Zero ProceduralMesh, zero custom Material objects:
--- guaranteed non-collidable in BeamNG 0.40 even after be:reloadCollision(), and zero material leaks.
local M = {
    visible = false,
    activeNamePrefix = nil,
    lastBuildInfo = nil,
}

-- Built-in BeamNG 0.40 unit cube: bb=(-0.5..0.5, -0.5..0.5, 0..1), bottom-center pivot,
-- material track_editor_marker with instanceDiffuse=true, instanceEmissive=true,
-- instanceOpacity=true, doubleSided=true.
local SHAPE_UNIT_BOX = "art/shapes/interface/track_editor_marker.dae"

local GROUND_Z = 0.03
local GROUND_THICKNESS = 0.025
local CHECKER_ROWS = 2
local CHECKER_ROW_DEPTH = 1.0
local CHECKER_BORDER_DEPTH = 0.16
local CHECKER_BORDER_GAP = 0.02

local PILLAR_CLEARANCE = 0.20
local PILLAR_WIDTH = 0.72
local PILLAR_DEPTH = 1.15
local PILLAR_BASE_BOTTOM = -0.15
local PILLAR_BASE_TOP = 0.85
local PILLAR_BASE_WIDTH = 0.98
local PILLAR_BASE_DEPTH = 1.45

local BANNER_BOTTOM_Z = 6.20
local BANNER_HEIGHT = 1.35
local BANNER_TOP_Z = BANNER_BOTTOM_Z + BANNER_HEIGHT
local BANNER_DEPTH = 0.56
local BANNER_RAIL_HEIGHT = 0.18
local BANNER_CHECKER_BOTTOM_Z = BANNER_BOTTOM_Z + BANNER_RAIL_HEIGHT
local BANNER_CHECKER_HEIGHT = BANNER_HEIGHT - BANNER_RAIL_HEIGHT * 2
local BANNER_CHECKER_DEPTH = BANNER_DEPTH + 0.08

local BEACON_BASE_TOP = BANNER_TOP_Z + 0.15
local BEACON_TOP = BEACON_BASE_TOP + 0.40
local BEACON_LIGHT_Z = BEACON_TOP + 0.10

local APPROACH_DISTANCES = { 10, 20 }
local APPROACH_PYLON_OFFSET = 0.55
local APPROACH_DASHES = {
    { -20.0, -16.0 },
    { -13.0, -9.0 },
    { -6.0, -2.0 },
}

-- Linear RGBA strings for instanceColor on track_editor_marker (opaque a=1).
local COLORS = {
    graphite = "0.08 0.09 0.11 1",
    black = "0.03 0.03 0.04 1",
    white = "0.94 0.95 0.97 1",
    accent = "0.96 0.24 0.02 1",
    beacon = "1 0.58 0.12 1",
}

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

local function createStaticBox(name, x, y, z, qz, qw, sx, sy, sz, colorStr)
    if type(createObject) ~= "function" then return nil, "createObject_unavailable" end
    local ok, obj = pcall(createObject, "TSStatic")
    if not ok or not obj then return nil, "tsstatic_create_failed" end
    local setupOk, setupErr = pcall(function()
        obj.canSave = false
        obj.useInstanceRenderData = true
        obj.scale = vec3(sx, sy, sz)
        if type(obj.setField) == "function" then
            obj:setField("shapeName", 0, SHAPE_UNIT_BOX)
            obj:setField("collisionType", 0, "None")
            obj:setField("decalType", 0, "None")
            obj:setField("instanceColor", 0, colorStr)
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
            obj:setPosRot(x, y, z, 0, 0, qz, qw)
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
        pcall(function() light:setField("color", 0, "1 0.55 0.15 1") end)
        pcall(function() light:setField("radius", 0, "11") end)
        pcall(function() light:setField("brightness", 0, "1.8") end)
        pcall(function() light:setField("castShadows", 0, "false") end)
    end
    local regOk, regRes = pcall(function() return light:registerObject(name) end)
    if not regOk or regRes == false or not objectAlive(light) then
        deleteSceneObject(light)
        return nil
    end
    pcall(function()
        if type(light.setPosition) == "function" then
            light:setPosition(vec3(x, y, z))
        elseif type(light.setPosRot) == "function" then
            light:setPosRot(x, y, z, 0, 0, 0, 1)
        end
    end)
    attachToMissionGroup(light)
    return light
end

--- Computes the declarative list of TSStatic box descriptors for the finish arch.
--- Local frame: u along forward (fx, fy), v along right (fy, -fx), w along world +Z.
--- Each descriptor places a bottom-center unit box at (u, v, w0) with size (sv, su, sw).
local function buildArchParts(width)
    local parts = {}
    local function addPart(tag, u, v, w0, sv, su, sw, colorKey)
        parts[#parts + 1] = {
            tag = tag,
            u = u,
            v = v,
            w = w0,
            sx = sv, -- local X = track right
            sy = su, -- local Y = track forward
            sz = sw, -- local Z = height
            color = COLORS[colorKey],
        }
    end

    local halfWidth = width * 0.5
    local cols = math.max(8, math.floor(width / 1.65 + 0.5))
    if cols % 2 == 1 then cols = cols + 1 end

    -- 1. Ground checkered finish line (2 rows across full finishWidth, slight lift above surface).
    local stripDepth = CHECKER_ROWS * CHECKER_ROW_DEPTH
    local uStart = -stripDepth * 0.5
    local colWidth = width / cols
    for r = 0, CHECKER_ROWS - 1 do
        local uCenter = uStart + (r + 0.5) * CHECKER_ROW_DEPTH
        for c = 0, cols - 1 do
            local vCenter = -halfWidth + (c + 0.5) * colWidth
            local colorKey = ((r + c) % 2 == 0) and "white" or "black"
            addPart(string.format("g_%d_%d", r, c),
                uCenter, vCenter, GROUND_Z, colWidth, CHECKER_ROW_DEPTH, GROUND_THICKNESS, colorKey)
        end
    end
    -- Front & back high-vis orange border strips framing the checkered line.
    local borderOffset = stripDepth * 0.5 + CHECKER_BORDER_GAP + CHECKER_BORDER_DEPTH * 0.5
    addPart("g_border_f", borderOffset, 0, GROUND_Z, width, CHECKER_BORDER_DEPTH, GROUND_THICKNESS, "accent")
    addPart("g_border_b", -borderOffset, 0, GROUND_Z, width, CHECKER_BORDER_DEPTH, GROUND_THICKNESS, "accent")

    -- 2. Side pillars outside playable track width (clear span > finishWidth).
    local innerEdge = halfWidth + PILLAR_CLEARANCE
    local pillarCenterOffset = innerEdge + PILLAR_WIDTH * 0.5
    local pillarCenters = { -pillarCenterOffset, pillarCenterOffset }
    for idx, pv in ipairs(pillarCenters) do
        local pTag = idx == 1 and "pl" or "pr"
        -- Base plinth
        addPart(pTag .. "_base", 0, pv, PILLAR_BASE_BOTTOM,
            PILLAR_BASE_WIDTH, PILLAR_BASE_DEPTH, PILLAR_BASE_TOP - PILLAR_BASE_BOTTOM, "graphite")
        -- Main column
        addPart(pTag .. "_col", 0, pv, PILLAR_BASE_TOP,
            PILLAR_WIDTH, PILLAR_DEPTH, BANNER_TOP_Z - PILLAR_BASE_TOP, "graphite")
        -- Bold racing bands
        addPart(pTag .. "_band1", 0, pv, 2.75, PILLAR_WIDTH + 0.08, PILLAR_DEPTH + 0.08, 0.55, "accent")
        addPart(pTag .. "_band2", 0, pv, 4.70, PILLAR_WIDTH + 0.08, PILLAR_DEPTH + 0.08, 0.45, "white")
        -- Beacon pedestal & glowing cap
        addPart(pTag .. "_bped", 0, pv, BANNER_TOP_Z, 0.68, 0.68, BEACON_BASE_TOP - BANNER_TOP_Z, "graphite")
        addPart(pTag .. "_bcap", 0, pv, BEACON_BASE_TOP, 0.52, 0.52, BEACON_TOP - BEACON_BASE_TOP, "beacon")
    end

    -- 3. Overhead crossbar / double-sided checkered banner (bottom >= 5.5m clearance).
    local bannerSpan = innerEdge * 2
    addPart("bar_rail_b", 0, 0, BANNER_BOTTOM_Z, bannerSpan, BANNER_DEPTH + 0.06, BANNER_RAIL_HEIGHT, "accent")
    addPart("bar_rail_t", 0, 0, BANNER_TOP_Z - BANNER_RAIL_HEIGHT,
        bannerSpan, BANNER_DEPTH + 0.06, BANNER_RAIL_HEIGHT, "accent")
    addPart("bar_core", 0, 0, BANNER_CHECKER_BOTTOM_Z, bannerSpan, BANNER_DEPTH, BANNER_CHECKER_HEIGHT, "graphite")

    local barCols = cols
    local barColW = bannerSpan / barCols
    for c = 0, barCols - 1 do
        local vCenter = -innerEdge + (c + 0.5) * barColW
        local colorKey = (c % 2 == 0) and "white" or "black"
        addPart("bar_c_" .. c, 0, vCenter, BANNER_CHECKER_BOTTOM_Z,
            barColW, BANNER_CHECKER_DEPTH, BANNER_CHECKER_HEIGHT, colorKey)
    end

    -- 4. Subtle approach framing (-forward): guide pylons & edge dashes.
    for i, dist in ipairs(APPROACH_DISTANCES) do
        local u = -dist
        for sIdx, side in ipairs({ -1, 1 }) do
            local v = side * (halfWidth + APPROACH_PYLON_OFFSET)
            addPart(string.format("py_%d_%d", i, sIdx), u, v, -0.10, 0.30, 0.30, 1.55, "accent")
        end
    end
    for i, dash in ipairs(APPROACH_DASHES) do
        local len = dash[2] - dash[1]
        local uCenter = (dash[1] + dash[2]) * 0.5
        for sIdx, side in ipairs({ -1, 1 }) do
            local vCenter = side * (halfWidth - 0.16)
            addPart(string.format("d_%d_%d", i, sIdx),
                uCenter, vCenter, GROUND_Z, 0.22, len, GROUND_THICKNESS, "accent")
        end
    end

    return parts, pillarCenters, innerEdge, cols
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
    local qz, qw = math.sin(yaw * 0.5), math.cos(yaw * 0.5)

    local parts, pillarCenters, innerEdge, cols = buildArchParts(width)
    for _, part in ipairs(parts) do
        local wx = cx + fx * part.u + rx * part.v
        local wy = cy + fy * part.u + ry * part.v
        local wz = cz + part.w
        local obj, err = createStaticBox(prefix .. "_" .. part.tag, wx, wy, wz, qz, qw,
            part.sx, part.sy, part.sz, part.color)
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
        shape = SHAPE_UNIT_BOX,
        width = width,
        clearSpan = innerEdge * 2,
        bannerClearance = BANNER_BOTTOM_Z,
        bannerTop = BANNER_TOP_Z,
        groundLift = GROUND_Z,
        checkerCols = cols,
        checkerRows = CHECKER_ROWS,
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
