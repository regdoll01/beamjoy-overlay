local M = { dependencies = { "beamjoy_avalanchePropPool" } }
local current

-- === Track and placement constants ===
local placement
local nextParticipantHoldToken = 0
local RETURN_MOVE_INTERVAL_MS = 500
local PARTICIPANT_HOLD_TIMEOUT_MS = 3000
local DEFAULT_PROP_POOL_SIZE_MAX = 12
-- The reserve pad footprint accommodates the measured enabled props.
local ROCK_HALF_WIDTH, ROCK_HALF_LENGTH, ROCK_HALF_HEIGHT = 0.62, 0.61, 0.58
local PAD_GAP, PAD_SURFACE_TOLERANCE = 0.5, 0.25
local PAD_LENGTH, PAD_WIDTH, PAD_THICKNESS = 12, 10, 1
local PAD_HALF_LENGTH, PAD_HALF_WIDTH = PAD_LENGTH * 0.5, PAD_WIDTH * 0.5
local PAD_GRID_COLS, PAD_GRID_ROWS = 4, 3
local PAD_MATERIAL_NAME = "bj_avalanche_reserve_pad"
local PAD_TRIGGER_MARGIN = 1.0

local function finiteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

-- === Bounded diagnostics ===
local pendingSinceMs = {}
local pendingSinceCount = 0
local pendingSinceSequence = 0
local activeDiagnosticScope
local activeDiagnosticScopeKey
local function diagnosticKey(...)
    local encoded = {}
    for index = 1, select("#", ...) do
        local value = select(index, ...)
        local rendered = value == nil and "-" or tostring(value)
        encoded[index] = tostring(#rendered) .. ":" .. rendered
    end
    return table.concat(encoded, "|")
end
local function clearPendingSince(scopeKey)
    for key, entry in pairs(pendingSinceMs) do
        if scopeKey == nil or entry.scopeKey == scopeKey then
            pendingSinceMs[key] = nil
            pendingSinceCount = math.max(0, pendingSinceCount - 1)
        end
    end
end
local function pendingDiagnosticIdentity(context)
    local scope = activeDiagnosticScope or {}
    local identity = {
        reason = context.reason,
        sessionId = context.sessionId or scope.sessionId,
        round = context.round or scope.round,
        epoch = context.epoch or scope.epoch,
        poolGeneration = context.poolGeneration or scope.poolGeneration,
        generation = context.generation,
        vid = context.vid,
        slot = context.index or context.slot,
    }
    identity.scopeKey = diagnosticKey(identity.sessionId, identity.round, identity.epoch,
        identity.poolGeneration)
    identity.baseKey = diagnosticKey(identity.reason, identity.sessionId, identity.round,
        identity.epoch, identity.poolGeneration, identity.vid, identity.slot)
    identity.key = diagnosticKey(identity.reason, identity.sessionId, identity.round,
        identity.epoch, identity.poolGeneration, identity.generation, identity.vid, identity.slot)
    return identity
end
local function evictOldestPendingSince()
    local oldestKey, oldestSequence
    for key, entry in pairs(pendingSinceMs) do
        if oldestSequence == nil or entry.sequence < oldestSequence then
            oldestKey, oldestSequence = key, entry.sequence
        end
    end
    if oldestKey then
        pendingSinceMs[oldestKey] = nil
        pendingSinceCount = math.max(0, pendingSinceCount - 1)
    end
end
local function status(code)
    return { code = code }
end
local function diagnostic(code, context)
    if type(context) == "table" and type(context.reason) == "string" then
        local identity = pendingDiagnosticIdentity(context)
        for key, entry in pairs(pendingSinceMs) do
            if entry.baseKey == identity.baseKey and key ~= identity.key then
                pendingSinceMs[key] = nil
                pendingSinceCount = math.max(0, pendingSinceCount - 1)
            end
        end
        for field, value in pairs({ sessionId = identity.sessionId, round = identity.round,
            epoch = identity.epoch, poolGeneration = identity.poolGeneration }) do
            if context[field] == nil and value ~= nil then context[field] = value end
        end
        local now
        if type(GetCurrentTimeMillis) == "function" then
            local ok, value = pcall(GetCurrentTimeMillis)
            if ok then now = value end
        end
        if type(now) == "number" and now == now and now ~= math.huge and now ~= -math.huge then
            local entry = pendingSinceMs[identity.key]
            if code == "prop_sync_pending" then
                if not entry then
                    if pendingSinceCount >= 64 then evictOldestPendingSince() end
                    pendingSinceSequence = pendingSinceSequence + 1
                    entry = { started = now, sequence = pendingSinceSequence,
                        baseKey = identity.baseKey, scopeKey = identity.scopeKey }
                    pendingSinceMs[identity.key] = entry
                    pendingSinceCount = pendingSinceCount + 1
                end
                context.waitMs = math.max(0, now - entry.started)
            elseif entry then
                context.waitMs = math.max(0, now - entry.started)
                pendingSinceMs[identity.key] = nil
                pendingSinceCount = math.max(0, pendingSinceCount - 1)
            end
            context.stage = context.stage or context.reason
        end
    end
    return { code = code, context = context }
end
local function cleanupError(operation, err)
    if type(log) == "function" then pcall(log, "E", "BeamJoy Avalanche", operation .. " failed: " .. tostring(err)) end
end

-- === Track, arena and reserve-pad geometry ===
local function inclineSpawnPoints(route, profile, poolSize, maxPoolSize)
    maxPoolSize = maxPoolSize or DEFAULT_PROP_POOL_SIZE_MAX
    if type(route) ~= "table" or type(route.samples) ~= "table" or type(route.forward) ~= "table"
        or type(route.start) ~= "table" then return nil, "route_data_invalid" end
    local best, bestZ
    for i = 2, #route.samples do
        local a, b = route.samples[i - 1], route.samples[i]
        local distance = b.progress - a.progress
        local slope = distance > 0 and (b.z - a.z) / distance or 0
        -- Forward travels uphill on supported Avalanche tracks. Select the highest actual
        -- inclined spline segment, never editor-space or the flat finish plateau.
        if slope > 0.12 and (not bestZ or b.z > bestZ) then best, bestZ = { a = a, b = b, slope = slope }, b.z end
    end
    if not best then return nil, "no_uphill_segment" end
    local width = math.min(best.a.width or route.width or 10, best.b.width or route.width or 10)
    if width < 5 then return nil, "incline_too_narrow" end
    local points = {}
    local progressSamples = type(profile) == "table" and type(profile.spawnProgress) == "table"
        and profile.spawnProgress or nil
    local pointCount = poolSize
    if not finiteNumber(pointCount) or pointCount < 1 or pointCount > maxPoolSize then
        return nil, "route_profile_invalid"
    end
    for i = 1, pointCount do
        local fraction
        if progressSamples and #progressSamples >= poolSize then
            fraction = tonumber(progressSamples[i])
        elseif progressSamples and #progressSamples >= 2 then
            fraction = tonumber(progressSamples[1]) + (tonumber(progressSamples[#progressSamples])
                - tonumber(progressSamples[1])) * ((i - 1) / math.max(1, poolSize - 1))
        else
            fraction = 0.78 - (i - 1) * 0.12
        end
        if not finiteNumber(fraction) or fraction <= 0 or fraction >= 1 then return nil, "route_profile_invalid" end
        local progress = best.a.progress + (best.b.progress - best.a.progress) * fraction
        local height = best.a.z + (best.b.z - best.a.z) * fraction
        local lane = (i - (poolSize + 1) / 2) * math.min(1.35, width / (poolSize + 1))
        points[i] = {
            x = route.start.x + route.forward.x * progress + route.forward.y * lane,
            y = route.start.y + route.forward.y * progress - route.forward.x * lane,
            z = height,
            slope = best.slope,
        }
    end
    local lift = type(profile) == "table" and tonumber(profile.height) or 1
    if not finiteNumber(lift) or lift < 0 or lift > 10 then return nil, "route_profile_invalid" end
    for _, point in ipairs(points) do point.height = lift end
    return points
end

local function arenaBounds(offsetX)
    return {
        minX = offsetX - 1000,
        maxX = offsetX + 1400,
        minY = -1300,
        maxY = 1400,
        minZ = 200,
        maxZ = 900,
    }
end

-- Compare live reset-trigger centers to the two vetted prefab assets after translation.
-- Fail before creating any network props if the engine did not move the child objects.
local resetTriggers = {
    Bumps = {
        { 199.783981, -194.433517, 255.235764, scale = { 12.8787107, 12.1229496, 18.0022717 } },
        { 199.783981, 194.65657, 245.712494, scale = { 176.423401, 1000, 5.18234634 } },
    },
    ["Straight Up"] = {
        { 185.459076, 404.60672, 643.588684, scale = { 25.7749157, 3.55912304, 6.633008 },
            rotationMatrix = { 0.973101139, -0.230378345, 0, 0.230378345, 0.973101139, 0, 0, 0, 1 } },
        { 158.345215, 308.204529, 636.93396, scale = { 433.176758, 1000, 6.633008 },
            rotationMatrix = { 0.973101139, -0.230378345, 0, 0.230378345, 0.973101139, 0, 0, 0, 1 } },
    },
}

local function normalize2D(x, y, fallbackX, fallbackY)
    local len = finiteNumber(x) and finiteNumber(y) and math.sqrt(x * x + y * y) or 0
    if len > 1e-6 then return { x = x / len, y = y / len } end
    return { x = fallbackX, y = fallbackY }
end

local function parseTriggerRotation(child, preset)
    if child and type(child.getTransform) == "function" then
        local ok, transform = pcall(function() return child:getTransform() end)
        if ok and transform and type(transform.getColumn) == "function" then
            local c0Ok, c0 = pcall(function() return transform:getColumn(0) end)
            local c1Ok, c1 = pcall(function() return transform:getColumn(1) end)
            if c0Ok and c0 and c1Ok and c1 and finiteNumber(c0.x) and finiteNumber(c0.y)
                and finiteNumber(c1.x) and finiteNumber(c1.y) then
                local ax = normalize2D(c0.x, c0.y, 1, 0)
                local ay = normalize2D(c1.x, c1.y, -ax.y, ax.x)
                return ax, ay, math.abs(tonumber(c0.z) or 0), math.abs(tonumber(c1.z) or 0), 1
            end
        end
    end
    local matrix = child and type(child.getRotationMatrix) == "function"
        and select(2, pcall(function() return child:getRotationMatrix() end))
        or (child and type(child.rotationMatrix) == "table" and child.rotationMatrix)
        or (preset and preset.rotationMatrix)
    if type(matrix) == "table" and #matrix >= 9 then
        local ax = normalize2D(tonumber(matrix[1]), tonumber(matrix[4]), 1, 0)
        local ay = normalize2D(tonumber(matrix[2]), tonumber(matrix[5]), -ax.y, ax.x)
        return ax, ay, math.abs(tonumber(matrix[7]) or 0), math.abs(tonumber(matrix[8]) or 0),
            math.abs(tonumber(matrix[9]) or 1)
    end
    return { x = 1, y = 0 }, { x = 0, y = 1 }, 0, 0, 1
end

local function collectResetTriggers(trackId, offsetX)
    local boxes = {}
    local presets = trackId and resetTriggers[trackId] or nil
    for i, name in ipairs({ "avalancheResetTrigger", "avalancheResetTrigger1" }) do
        local preset = presets and presets[i] or nil
        local child
        if scenetree and type(scenetree.findObject) == "function" then
            local ok, found = pcall(scenetree.findObject, name)
            if ok then child = found end
        end
        local box
        if child then
            local posOk, pos = pcall(function() return child:getPosition() end)
            local scale
            if type(child.getScale) == "function" then
                local sOk, x, y, z = pcall(function()
                    local s = child:getScale()
                    return s.x, s.y, s.z
                end)
                if sOk and finiteNumber(x) and finiteNumber(y) and finiteNumber(z) then
                    scale = { math.abs(x), math.abs(y), math.abs(z) }
                end
            end
            if not scale and type(child.getWorldBox) == "function" then
                local wbOk, wb = pcall(function() return child:getWorldBox() end)
                local minV = wbOk and wb and (wb.minExtents or wb.min) or nil
                local maxV = wbOk and wb and (wb.maxExtents or wb.max) or nil
                if minV and maxV and finiteNumber(minV.x) and finiteNumber(maxV.x)
                    and finiteNumber(minV.y) and finiteNumber(maxV.y)
                    and finiteNumber(minV.z) and finiteNumber(maxV.z) then
                    box = {
                        cx = (minV.x + maxV.x) * 0.5,
                        cy = (minV.y + maxV.y) * 0.5,
                        minZ = minV.z,
                        maxZ = maxV.z,
                        hx = (maxV.x - minV.x) * 0.5,
                        hy = (maxV.y - minV.y) * 0.5,
                        ax = { x = 1, y = 0 },
                        ay = { x = 0, y = 1 },
                    }
                end
            end
            if not box and posOk and pos and finiteNumber(pos.x) and finiteNumber(pos.y)
                and finiteNumber(pos.z) then
                scale = scale or (preset and preset.scale) or { 1, 1, 1 }
                local ax, ay, axz, ayz, azz = parseTriggerRotation(child, preset)
                local hx, hy, hz = scale[1] * 0.5, scale[2] * 0.5, scale[3] * 0.5
                local extentZ = axz * hx + ayz * hy + azz * hz
                box = {
                    cx = pos.x, cy = pos.y,
                    minZ = pos.z - extentZ, maxZ = pos.z + extentZ,
                    hx = hx, hy = hy, ax = ax, ay = ay,
                }
            end
        elseif preset then
            local ax, ay, axz, ayz, azz = parseTriggerRotation(nil, preset)
            local scale = preset.scale or { 1, 1, 1 }
            local hx, hy, hz = scale[1] * 0.5, scale[2] * 0.5, scale[3] * 0.5
            local extentZ = axz * hx + ayz * hy + azz * hz
            box = {
                cx = preset[1] + (offsetX or 0), cy = preset[2],
                minZ = preset[3] - extentZ, maxZ = preset[3] + extentZ,
                hx = hx, hy = hy, ax = ax, ay = ay,
            }
        end
        if box then boxes[#boxes + 1] = box end
    end
    return boxes
end

local function padOverlapsTrigger(padSpec, trigger)
    local padMinZ = padSpec.topZ - PAD_THICKNESS - PAD_TRIGGER_MARGIN
    local padMaxZ = padSpec.topZ + ROCK_HALF_HEIGHT * 2 + PAD_TRIGGER_MARGIN
    if padMaxZ < trigger.minZ or padMinZ > trigger.maxZ then return false end
    local dx, dy = trigger.cx - padSpec.cx, trigger.cy - padSpec.cy
    local padHalfL = PAD_HALF_LENGTH + PAD_TRIGGER_MARGIN
    local padHalfW = PAD_HALF_WIDTH + PAD_TRIGGER_MARGIN
    for _, axis in ipairs({ padSpec.forward, padSpec.right, trigger.ax, trigger.ay }) do
        local dist = math.abs(dx * axis.x + dy * axis.y)
        local padProj = padHalfL * math.abs(padSpec.forward.x * axis.x + padSpec.forward.y * axis.y)
            + padHalfW * math.abs(padSpec.right.x * axis.x + padSpec.right.y * axis.y)
        local trigProj = trigger.hx * math.abs(trigger.ax.x * axis.x + trigger.ax.y * axis.y)
            + trigger.hy * math.abs(trigger.ay.x * axis.x + trigger.ay.y * axis.y)
        if dist > padProj + trigProj then return false end
    end
    return true
end

local function choosePadSpec(route, offsetX, trackId)
    if type(route) ~= "table" or type(route.samples) ~= "table" or #route.samples < 2
        or type(route.start) ~= "table" or type(route.forward) ~= "table"
        or not finiteNumber(route.start.x) or not finiteNumber(route.start.y)
        or not finiteNumber(route.forward.x) or not finiteNumber(route.forward.y)
        or (offsetX ~= 0 and offsetX ~= 2600) then
        return nil, "pad_route_invalid"
    end
    local forwardLen = math.sqrt(route.forward.x * route.forward.x + route.forward.y * route.forward.y)
    if not finiteNumber(forwardLen) or forwardLen < 1e-6 then
        return nil, "pad_route_invalid"
    end
    local forward = { x = route.forward.x / forwardLen, y = route.forward.y / forwardLen }
    local right = { x = forward.y, y = -forward.x }
    local routeLength = finiteNumber(route.length) and route.length
        or (finiteNumber(route.samples[#route.samples].progress) and finiteNumber(route.samples[1].progress)
            and (route.samples[#route.samples].progress - route.samples[1].progress) or nil)
    if not finiteNumber(routeLength) or routeLength < 10 then
        return nil, "pad_candidate_unavailable"
    end
    local maxWidth = finiteNumber(route.width) and route.width or 0
    for _, sample in ipairs(route.samples) do
        if finiteNumber(sample.width) then maxWidth = math.max(maxWidth, sample.width) end
    end
    if not finiteNumber(maxWidth) or maxWidth <= 0 then
        return nil, "pad_route_invalid"
    end
    local bounds = arenaBounds(offsetX)
    local progress = math.min(20, routeLength * 0.5)
    local startZ = finiteNumber(route.start.z) and route.start.z or bounds.minZ
    local baseTopZ = math.max(bounds.minZ + 5, math.min(bounds.maxZ - 20, startZ + 15))
    local triggers = collectResetTriggers(trackId, offsetX)
    for _, side in ipairs({ 1, -1 }) do
        local lateral = side * (maxWidth * 0.5 + 20 + PAD_HALF_WIDTH)
        local cx = route.start.x + forward.x * progress + right.x * lateral
        local cy = route.start.y + forward.y * progress + right.y * lateral
        local corners = {}
        local inBounds = true
        for _, du in ipairs({ -PAD_HALF_LENGTH, PAD_HALF_LENGTH }) do
            for _, dv in ipairs({ -PAD_HALF_WIDTH, PAD_HALF_WIDTH }) do
                local px = cx + forward.x * du + right.x * dv
                local py = cy + forward.y * du + right.y * dv
                if px < bounds.minX or px > bounds.maxX or py < bounds.minY or py > bounds.maxY then
                    inBounds = false
                    break
                end
                corners[#corners + 1] = { x = px, y = py }
            end
            if not inBounds then break end
        end
        if inBounds then
            local topZ = baseTopZ
            local terrainFits = true
            if be and type(be.getSurfaceHeightBelow) == "function" then
                local probeZ = math.min(bounds.maxZ, baseTopZ + 50)
                local probes = { { x = cx, y = cy } }
                for _, corner in ipairs(corners) do probes[#probes + 1] = corner end
                for _, pt in ipairs(probes) do
                    local ok, height = pcall(function()
                        return be:getSurfaceHeightBelow(vec3(pt.x, pt.y, probeZ))
                    end)
                    if ok and finiteNumber(height) then
                        if height + 2 > bounds.maxZ - 20 then
                            terrainFits = false
                            break
                        end
                        topZ = math.max(topZ, height + 2)
                    end
                end
            end
            if terrainFits and topZ - PAD_THICKNESS >= bounds.minZ
                and topZ + ROCK_HALF_HEIGHT * 2 <= bounds.maxZ then
                local candidate = {
                    cx = cx, cy = cy, topZ = topZ, side = side, progress = progress, lateral = lateral,
                    forward = forward, right = right, bounds = bounds,
                }
                local overlaps = false
                for _, trigger in ipairs(triggers) do
                    if padOverlapsTrigger(candidate, trigger) then
                        overlaps = true
                        break
                    end
                end
                if not overlaps then return candidate end
            end
        end
    end
    return nil, "pad_candidate_unavailable"
end

local function ensurePadMaterial()
    if scenetree and type(scenetree.findObject) == "function" then
        local ok, existing = pcall(scenetree.findObject, PAD_MATERIAL_NAME)
        if ok and existing then return PAD_MATERIAL_NAME end
    end
    if type(createObject) ~= "function" then return nil end
    local ok, mat = pcall(createObject, "Material")
    if not ok or not mat then return nil end
    mat.mapTo = PAD_MATERIAL_NAME
    mat.canSave = false
    if type(mat.setField) == "function" then
        mat:setField("diffuseColor", 0, "0.65 0.65 0.62 1")
        mat:setField("colorMap", 0, "core/art/trackBuilder/track_editor_base_d.dds")
        mat:setField("specularPower", 0, "8")
        mat:setField("specular", 0, "0.1 0.1 0.1 1")
        mat:setField("doubleSided", 0, "1")
        mat:setField("translucentBlendOp", 0, "None")
        mat:setField("materialTag0", 0, "beamng")
        mat:setField("groundType", 0, "CONCRETE")
    end
    local regOk, regRes = pcall(function() return mat:registerObject(PAD_MATERIAL_NAME) end)
    local exists = regOk and regRes ~= false and (type(simObjectExists) ~= "function" or simObjectExists(mat))
    if not exists then
        pcall(function() mat:delete() end)
        return nil
    end
    return PAD_MATERIAL_NAME
end

local function buildPadSubmesh(padSpec, materialName)
    local f, r = padSpec.forward, padSpec.right
    local hl, hw, dz = PAD_HALF_LENGTH, PAD_HALF_WIDTH, -PAD_THICKNESS
    local function pt(u, v, z)
        return { x = f.x * u + r.x * v, y = f.y * u + r.y * v, z = z }
    end
    local tfl, tfr = pt(hl, -hw, 0), pt(hl, hw, 0)
    local tbr, tbl = pt(-hl, hw, 0), pt(-hl, -hw, 0)
    local bfl, bfr = pt(hl, -hw, dz), pt(hl, hw, dz)
    local bbr, bbl = pt(-hl, hw, dz), pt(-hl, -hw, dz)
    local sub = { verts = {}, normals = {}, uvs = {}, faces = {}, material = materialName }
    local function addVert(pos, normal, u, v)
        local index = #sub.verts
        sub.verts[index + 1] = { x = pos.x, y = pos.y, z = pos.z }
        sub.normals[index + 1] = { x = normal.x, y = normal.y, z = normal.z }
        sub.uvs[index + 1] = { u = u, v = v }
        return index
    end
    local function addTri(a, b, c)
        local fList = sub.faces
        fList[#fList + 1] = { v = a, n = a, u = a }
        fList[#fList + 1] = { v = b, n = b, u = b }
        fList[#fList + 1] = { v = c, n = c, u = c }
    end
    -- Wound clockwise seen from the outside (same convention as BeamJoy props.lua).
    local function addQuad(aPos, bPos, cPos, dPos, normal, uSpan, vSpan)
        local a = addVert(aPos, normal, 0, 0)
        local b = addVert(bPos, normal, uSpan, 0)
        local c = addVert(cPos, normal, uSpan, vSpan)
        local d = addVert(dPos, normal, 0, vSpan)
        addTri(a, b, c)
        addTri(a, c, d)
    end
    addQuad(tfr, tbr, tbl, tfl, { x = 0, y = 0, z = 1 }, PAD_LENGTH, PAD_WIDTH)
    addQuad(bfl, bbl, bbr, bfr, { x = 0, y = 0, z = -1 }, PAD_LENGTH, PAD_WIDTH)
    addQuad(tfr, tfl, bfl, bfr, { x = f.x, y = f.y, z = 0 }, PAD_WIDTH, PAD_THICKNESS)
    addQuad(tbl, tbr, bbr, bbl, { x = -f.x, y = -f.y, z = 0 }, PAD_WIDTH, PAD_THICKNESS)
    addQuad(tbr, tfr, bfr, bbr, { x = r.x, y = r.y, z = 0 }, PAD_LENGTH, PAD_THICKNESS)
    addQuad(tfl, tbl, bbl, bfl, { x = -r.x, y = -r.y, z = 0 }, PAD_LENGTH, PAD_THICKNESS)
    return sub
end

local function createPadMesh(padSpec)
    if type(createObject) ~= "function" then return nil, "pad_candidate_unavailable" end
    local materialName = ensurePadMaterial()
    if not materialName then return nil, "pad_candidate_unavailable" end
    local ok, obj = pcall(createObject, "ProceduralMesh")
    if not ok or not obj then return nil, "pad_candidate_unavailable" end
    obj.canSave = false
    local regOk, regRes = pcall(function() return obj:registerObject("") end)
    local exists = regOk and regRes ~= false and (type(simObjectExists) ~= "function" or simObjectExists(obj))
    if not exists then
        pcall(function() obj:delete() end)
        return nil, "pad_candidate_unavailable"
    end
    local submesh = buildPadSubmesh(padSpec, materialName)
    local built, buildRes = pcall(function()
        local meshRes = obj:createMesh({ { submesh } })
        if meshRes == false then return false end
        obj:setPosition(vec3(padSpec.cx, padSpec.cy, padSpec.topZ))
        return true
    end)
    if not built or buildRes == false then
        pcall(function() obj:delete() end)
        return nil, "pad_candidate_unavailable"
    end
    if scenetree and type(scenetree.findObject) == "function" then
        local groupOk, missionGroup = pcall(scenetree.findObject, "MissionGroup")
        if groupOk and missionGroup and type(missionGroup.addObject) == "function" then
            pcall(function() missionGroup:addObject(obj) end)
        end
    end
    if be and type(be.reloadCollision) == "function" then
        local reloadOk, reloadRes = pcall(function() return be:reloadCollision() end)
        if not reloadOk or reloadRes == false then
            pcall(function() obj:delete() end)
            pcall(function() be:reloadCollision() end)
            return nil, "pad_candidate_unavailable"
        end
    end
    return obj
end

local function reservePadPoints(route, offsetX, poolSize, padSpec, maxPoolSize)
    maxPoolSize = maxPoolSize or DEFAULT_PROP_POOL_SIZE_MAX
    if type(route) ~= "table" or type(route.samples) ~= "table" or #route.samples < 2
        or type(route.start) ~= "table" or type(route.forward) ~= "table"
        or (offsetX ~= 0 and offsetX ~= 2600) or not finiteNumber(poolSize)
        or poolSize < 1 or poolSize > maxPoolSize or poolSize % 1 ~= 0 then
        return nil, "pad_route_invalid"
    end
    local spec, specErr = padSpec, nil
    if not spec then
        spec, specErr = choosePadSpec(route, offsetX)
        if not spec then return nil, specErr or "pad_candidate_unavailable" end
    end
    local bounds = spec.bounds or arenaBounds(offsetX)
    local stepAlong = ROCK_HALF_LENGTH * 2 + PAD_GAP
    local stepAcross = ROCK_HALF_WIDTH * 2 + PAD_GAP
    local probes = { { 0, 0 }, { ROCK_HALF_LENGTH, ROCK_HALF_WIDTH },
        { ROCK_HALF_LENGTH, -ROCK_HALF_WIDTH }, { -ROCK_HALF_LENGTH, ROCK_HALF_WIDTH },
        { -ROCK_HALF_LENGTH, -ROCK_HALF_WIDTH } }
    local row = {}
    for index = 1, poolSize do
        local col = (index - 1) % PAD_GRID_COLS
        local gridRow = math.floor((index - 1) / PAD_GRID_COLS)
        if gridRow >= PAD_GRID_ROWS then return nil, "pad_candidate_unavailable" end
        local alongOffset = (col - (PAD_GRID_COLS - 1) * 0.5) * stepAlong
        local acrossOffset = (gridRow - (PAD_GRID_ROWS - 1) * 0.5) * stepAcross
        local x = spec.cx + spec.forward.x * alongOffset + spec.right.x * acrossOffset
        local y = spec.cy + spec.forward.y * alongOffset + spec.right.y * acrossOffset
        local heights = {}
        for _, probe in ipairs(probes) do
            local px = x + spec.forward.x * probe[1] + spec.right.x * probe[2]
            local py = y + spec.forward.y * probe[1] + spec.right.y * probe[2]
            if px < bounds.minX or px > bounds.maxX or py < bounds.minY or py > bounds.maxY then
                return nil, "pad_candidate_unavailable"
            end
            local ok, height = pcall(function()
                return be:getSurfaceHeightBelow(vec3(px, py, spec.topZ + 5))
            end)
            if not ok then return nil, "pad_surface_query_failed" end
            if not finiteNumber(height) or height < bounds.minZ
                or height + ROCK_HALF_HEIGHT * 2 > bounds.maxZ
                or math.abs(height - spec.topZ) > PAD_SURFACE_TOLERANCE then
                return nil, "pad_candidate_unavailable"
            end
            heights[#heights + 1] = height
        end
        local low, high = math.huge, -math.huge
        for _, height in ipairs(heights) do
            low, high = math.min(low, height), math.max(high, height)
        end
        if high - low > PAD_SURFACE_TOLERANCE then return nil, "pad_candidate_unavailable" end
        row[index] = { x = x, y = y, surfaceZ = heights[1], z = heights[1] + ROCK_HALF_HEIGHT + 0.1 }
    end
    return row
end

local function prefabTriggersMatch(id, offsetX)
    local expected = resetTriggers[id]
    if not expected then return false end
    for i, point in ipairs(expected) do
        local name = i == 1 and "avalancheResetTrigger" or "avalancheResetTrigger1"
        local child = scenetree.findObject(name)
        local pos = child and child:getPosition()
        if not pos or not finiteNumber(pos.x) or not finiteNumber(pos.y) or not finiteNumber(pos.z) or math.abs(pos.x - point[1] - offsetX) > 1
            or math.abs(pos.y - point[2]) > 1 or math.abs(pos.z - point[3]) > 1 then return false end
    end
    return true
end

-- === Route spline and vehicle placement ===
local function buildLinearRoute(trackData)
    if type(trackData) ~= "table" or type(trackData.length) ~= "number" or trackData.length <= 0
        or type(trackData.subTrackPositions) ~= "table" or type(trackData.subPieces) ~= "table"
        or #trackData.subTrackPositions ~= 1 or #trackData.subPieces ~= 1 then
        return nil
    end
    local start = trackData.subTrackPositions[1]
    local pieces = trackData.subPieces[1]
    if type(start) ~= "table" or type(start.x) ~= "number" or type(start.y) ~= "number"
        or type(start.z) ~= "number" or type(start.hdg) ~= "number" or type(pieces) ~= "table" then
        return nil
    end
    if type(pieces[1]) ~= "table" or pieces[1].piece ~= "init" or not pieces[2]
        or pieces[2].piece ~= "freeForward" then return nil end
    for _, piece in ipairs(pieces) do
        if type(piece) ~= "table" then return nil end
        if piece.piece ~= "init" and piece.piece ~= "freeForward" then return nil end
        if piece.piece == "freeForward" and (not tonumber(piece.length) or tonumber(piece.length) <= 0) then return nil end
    end
    -- Do not derive world coordinates from JSON's editor-space `length` or heading convention.
    -- The loaded spline builder below provides the actual world-space centerline.
    return true
end

local function routeFromBuilder(builder)
    if type(builder.getSegmentInfo) ~= "function" or type(builder.getEndOfTrack) ~= "function" then return nil end
    local first = builder.getSegmentInfo(2)
    local last = builder.getEndOfTrack()
    if type(first) ~= "table" or type(last) ~= "table"
        or type(first.points) ~= "table" or #first.points < 2
        or type(last.points) ~= "table" or #last.points == 0 then
        return nil
    end
    -- segment.origin/position are UNSCALED editor coordinates, NOT world coordinates.
    -- The mesh and Track Builder's positionVehicle use points/markerInfo instead.
    -- Live Bumps: segment origin (50,-50,250), actual surface (200,-200,249.8).
    local startPoint, finishPoint = first.points[1], last.points[#last.points]
    local start, firstEnd, finishBase = startPoint.position, first.points[#first.points].position, finishPoint.position
    if not start or not firstEnd or not finishBase then return nil end
    local dx, dy = tonumber(firstEnd.x) - tonumber(start.x), tonumber(firstEnd.y) - tonumber(start.y)
    local firstLength = math.sqrt(dx * dx + dy * dy)
    if firstLength < 0.1 then return nil end
    local forwardX, forwardY = dx / firstLength, dy / firstLength
    local endDx, endDy = tonumber(finishBase.x) - tonumber(start.x), tonumber(finishBase.y) - tonumber(start.y)
    local routeLength = endDx * forwardX + endDy * forwardY
    local lateralDrift = math.abs(endDx * forwardY - endDy * forwardX)
    if routeLength < 10 or lateralDrift > 1 then return nil end
    local startOffset = tonumber(startPoint.zOffset) or 0
    local finishOffset = tonumber(finishPoint.zOffset) or 0
    local startWidth = tonumber(startPoint.width) or 10
    local finishWidth = tonumber(finishPoint.width) or startWidth
    local samples = {}
    local lastIndex = tonumber(last.index)
    if not lastIndex or lastIndex < 2 or lastIndex > 4096 then return nil end
    for i = 2, lastIndex do
        local segment = builder.getSegmentInfo(i)
        for _, point in ipairs(segment and segment.points or {}) do
            local p = point.position
            if p then
                local progress = (tonumber(p.x) - tonumber(start.x)) * forwardX
                    + (tonumber(p.y) - tonumber(start.y)) * forwardY
                if #samples == 0 or progress > samples[#samples].progress + 0.001 then
                    samples[#samples + 1] = {
                        progress = progress,
                        z = tonumber(p.z) + (tonumber(point.zOffset) or 0),
                        width = tonumber(point.width) or startWidth,
                    }
                end
            end
        end
    end
    if #samples < 2 then return nil end
    return {
        start = { x = tonumber(start.x), y = tonumber(start.y), z = tonumber(start.z) + startOffset },
        finish = {
            x = tonumber(finishBase.x),
            y = tonumber(finishBase.y),
            z = tonumber(finishBase.z) + finishOffset,
        },
        forward = { x = forwardX, y = forwardY },
        width = startWidth,
        finishWidth = finishWidth,
        length = routeLength,
        samples = samples,
    }
end

local function applyLayout(route, layout)
    if layout == nil then return true end
    if type(layout) ~= "table" or type(layout.spawns) ~= "table" or #layout.spawns < 1 then return false end
    local spawns = {}
    for _, point in ipairs(layout.spawns) do
        if type(point) ~= "table" or not finiteNumber(point.x) or not finiteNumber(point.y) or not finiteNumber(point.z) then return false end
        local dx, dy = point.x - route.start.x, point.y - route.start.y
        local progress = dx * route.forward.x + dy * route.forward.y
        local lateral = math.abs(dx * route.forward.y - dy * route.forward.x)
        if progress < 0 or progress > route.length or lateral > route.width / 2 - 1 then return false end
        spawns[#spawns + 1] = { x = point.x, y = point.y, z = point.z }
    end
    local finish = layout.finish
    if type(finish) ~= "table" or not finiteNumber(finish.x) or not finiteNumber(finish.y) or not finiteNumber(finish.z)
        or not finiteNumber(finish.width) or finish.width <= 0 or not finiteNumber(finish.height) or finish.height <= 0 then
        return false
    end
    local dx, dy = finish.x - route.finish.x, finish.y - route.finish.y
    -- Reject a stale layout if someone moves/changes the track in the editor.
    if dx * dx + dy * dy > 25 or math.abs(finish.z - route.finish.z) > 2 then return false end
    route.spawns = spawns
    route.finish = { x = finish.x, y = finish.y, z = finish.z }
    route.finishWidth, route.finishHeight = finish.width, finish.height
    route.finishProgress = (finish.x - route.start.x) * route.forward.x + (finish.y - route.start.y) * route.forward.y
    return true
end


-- === Round teardown ===
local function cleanup()
    clearPendingSince()
    local old = current
    if not old then return true end
    old.ready = false
    beamjoy_avalanchePropPool.retire(current)
    local failed = false
    if old.prefabSpawned and not old.prefabRemoved then
        if type(removePrefab) == "function" then
            local ok, result = pcall(removePrefab, old.trackName)
            if ok and result ~= false then old.prefabRemoved = true
            else failed = true; cleanupError("removePrefab", ok and "returned false" or result) end
        else
            failed = true; cleanupError("removePrefab", "API unavailable")
        end
    end
    if old.builder and not old.trackRemoved then
        if type(old.builder.removeTrack) == "function" then
            local ok, result = pcall(old.builder.removeTrack)
            if ok and result ~= false then old.trackRemoved = true
            else failed = true; cleanupError("builder.removeTrack", ok and "returned false" or result) end
        else
            failed = true; cleanupError("builder.removeTrack", "API unavailable")
        end
    end
    if old.padMesh and not old.padMeshDeleted then
        local delOk, delRes = pcall(function()
            if type(simObjectExists) ~= "function" or simObjectExists(old.padMesh) then
                return old.padMesh:delete()
            end
            return true
        end)
        if delOk and delRes ~= false then
            old.padMeshDeleted = true
            old.padMesh = nil
            old.padSpec = nil
        else
            failed = true
            cleanupError("deletePadMesh", delOk and "returned false" or delRes)
        end
    end
    if old.padMeshDeleted and not old.padMeshRemoved then
        local reloadOk, reloadRes = true, true
        if be and type(be.reloadCollision) == "function" then
            reloadOk, reloadRes = pcall(function() return be:reloadCollision() end)
        end
        if reloadOk and reloadRes ~= false then
            old.padMeshRemoved = true
        else
            failed = true
            cleanupError("reloadPadCollision", reloadOk and "returned false" or reloadRes)
        end
    end
    local propsRemoved = beamjoy_avalanchePropPool.pollRetiredProps(old)
    if failed or not propsRemoved then return false end
    current = nil
    return true
end

-- === Prop pool and cycle entry points ===
local propEnvironment = {
    getCurrent = function() return current end,
    inclineSpawnPoints = inclineSpawnPoints,
    reservePadPoints = reservePadPoints,
    diagnostic = diagnostic,
}

local function updatePropsImpl(state)
    return beamjoy_avalanchePropPool.update(current, state, propEnvironment)
end

function M.onPropReleaseAck(...)
    return beamjoy_avalanchePropPool.onPropReleaseAck(current, diagnostic, ...)
end

function M.requestPropCycleReset(state, vehicleId)
    return beamjoy_avalanchePropPool.requestPropCycleReset(current, state, vehicleId)
end

function M.onPropCycleResetAck(...)
    return beamjoy_avalanchePropPool.onPropCycleResetAck(current, ...)
end

-- === Vehicle placement, finish detection & lifecycle API ===
local function ownPlayerName()
    local ok, name = pcall(function() return MPConfig.getNickname() end)
    return ok and type(name) == "string" and name or nil
end

function M.placeForRound(state)
    if not M.isTrackReady(state) or not state.round then
        return false, status("track_unavailable")
    end
    if placement then
        if placement.sessionId == state.sessionId and placement.round == state.round
            and placement.epoch == tonumber(state.epoch) then
            local objectOk, object = pcall(function() return be:getObjectByID(placement.vid) end)
            local own = beamjoy_vehicles.getVehicle(placement.vid, true)
            if not objectOk or object ~= placement.vehicle or not own or own.isLocal ~= true or own.veh ~= object then
                return false, status("vehicle_unavailable")
            end
            if not placement.holdAck then
                if GetCurrentTimeMillis() >= placement.holdDeadlineAtMs then
                    return false, status("participant_hold_timeout")
                end
                return false, status("participant_hold_pending")
            end
            if placement.vehicle.froze ~= "1" then return false, status("participant_hold_pending") end
            local speed = beamjoy_avalanchePropPool.frozenVelocity(placement.vehicle)
            if speed == nil or speed > 0.05 then return false, status("participant_hold_pending") end
            if not placement.placed then
                local now = GetCurrentTimeMillis()
                if now >= (placement.nextMoveAt or 0) then
                    placement.nextMoveAt = now + RETURN_MOVE_INTERVAL_MS
                    local moved, result = pcall(beamjoy_vehicles.setVehiclePositionRotation, placement.vehicle,
                        placement.startPosition, placement.startDirection, placement.startUp, { cling = false })
                    if not moved or result == false then
                        cleanupError("start placement", result)
                        return false, status("spawn_failed")
                    end
                end
                local got, pos = pcall(function() return placement.vehicle:getPosition() end)
                if not got or not pos then return false, status("start_placement_pending") end
                local dx, dy, dz = pos.x - placement.startPosition.x, pos.y - placement.startPosition.y,
                    pos.z - placement.startPosition.z
                if dx * dx + dy * dy + dz * dz > 1 then return false, status("start_placement_pending") end
                placement.placed = true
                placement.nextMoveAt = nil
            end
            return true
        end
        return false, status("return_pending")
    end
    local selfName = ownPlayerName()
    local slot
    for _, participant in ipairs(state.participants or {}) do
        if participant.playerName == selfName then slot = participant.startSlot; break end
    end
    local startCount = state.startCount
    if type(slot) ~= "number" or type(startCount) ~= "number" or slot < 1 or slot > startCount then
        return false, status("spawn_failed")
    end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.veh.jbeam == beamjoy_vehicles.WALKING or
        own.type == beamjoy_vehicles.TYPES.PROP then
        return false, status("vehicle_unavailable")
    end
    local route = current.route
    local registered = beamjoy_vehicles.getVehicle(own.vid, true)
    if not registered or registered.isLocal ~= true or registered.veh ~= own.veh then
        return false, status("vehicle_unavailable")
    end
    local fixedSpawn = route.spawns and route.spawns[slot]
    if route.spawns and (not fixedSpawn or startCount > #route.spawns) then
        return false, status("spawn_failed")
    end
    local row = math.floor((slot - 1) / 4)
    local participantsInRow = math.min(4, startCount - row * 4)
    local lane = (slot - row * 4) - (participantsInRow + 1) / 2
    -- BeamNG's spline heading zero points along +Y; derive the right-hand side from
    -- the actual first segment and center every occupied grid row (including solo).
    local lateralX, lateralY = route.forward.y, -route.forward.x
    local progress = fixedSpawn and ((fixedSpawn.x - route.start.x) * route.forward.x
        + (fixedSpawn.y - route.start.y) * route.forward.y) or (3 + row * 5)
    local a, b
    for i = 2, #route.samples do
        if route.samples[i].progress >= progress then
            a, b = route.samples[i - 1], route.samples[i]
            break
        end
    end
    if not a or not b then return false, status("spawn_failed") end
    local fraction = (progress - a.progress) / (b.progress - a.progress)
    local height = a.z + (b.z - a.z) * fraction
    if fixedSpawn and math.abs(fixedSpawn.z - height) > 2 then return false, status("spawn_failed") end
    local width = a.width + (b.width - a.width) * fraction
    local spacing = math.min(2.5, math.max(0, width - 3) / math.max(1, participantsInRow - 1))
    local pos = vec3(
        route.start.x + route.forward.x * progress + lateralX * lane * spacing,
        route.start.y + route.forward.y * progress + lateralY * lane * spacing,
        height + 1
    )
    if fixedSpawn then pos = vec3(fixedSpawn.x, fixedSpawn.y, height + 1) end
    -- A missing/wrong collision surface must not drop the player from the sky again.
    local surface = be:getSurfaceHeightBelow(vec3(pos.x, pos.y, height + 5))
    if type(surface) ~= "number" or surface ~= surface or math.abs(surface - height) > 2 then
        return false, status("spawn_failed")
    end
    pos.z = surface + 1
    local slope = (b.z - a.z) / (b.progress - a.progress)
    local dir = vec3(route.forward.x, route.forward.y, slope)
    local up = vec3(-route.forward.x * slope, -route.forward.y * slope, 1)
    local poseOk, savedPosition, direction, savedUp =
        pcall(beamjoy_vehicles.getVehiclePositionRotation, own.veh)
    if not poseOk or not savedPosition or not direction or not savedUp then
        return false, status("vehicle_unavailable")
    end
    nextParticipantHoldToken = nextParticipantHoldToken + 1
    local token = nextParticipantHoldToken
    placement = {
        sessionId = state.sessionId, round = state.round, vid = own.vid, vehicle = own.veh,
        position = savedPosition, direction = direction, up = savedUp,
        epoch = tonumber(state.epoch), startPosition = pos, startDirection = dir, startUp = up, holdToken = token,
        holdDeadlineAtMs = GetCurrentTimeMillis() + PARTICIPANT_HOLD_TIMEOUT_MS,
    }
    local callback = string.format("beamjoy_avalanche.onParticipantHoldAck(%d, %d, %d, %d, %q)",
        own.vid, token, state.round, placement.epoch, placement.sessionId)
    local queued, err = pcall(function()
        own.veh:queueLuaCommand("controller.setFreeze(1); obj:queueGameEngineLua(" .. string.format("%q", callback) .. ")")
    end)
    if not queued then
        cleanupError("participant hold", err)
        return false, status("participant_hold_command_failed")
    end
    own.veh.froze = "1"
    if placement.holdAck then return M.placeForRound(state) end
    return false, status("participant_hold_pending")
end

function M.onParticipantHoldAck(vehicleId, token, round, epoch, sessionId)
    local pose = placement
    if not pose or tonumber(vehicleId) ~= tonumber(pose.vid) or tonumber(token) ~= pose.holdToken
        or tonumber(round) ~= tonumber(pose.round) or tonumber(epoch) ~= pose.epoch
        or sessionId ~= pose.sessionId then return false end
    local objectOk, object = pcall(function() return be:getObjectByID(pose.vid) end)
    local own = beamjoy_vehicles.getVehicle(pose.vid, true)
    if not objectOk or object ~= pose.vehicle or not own or own.isLocal ~= true or own.veh ~= object then return false end
    pose.holdAck = true
    return true
end

function M.releaseParticipantHold(state)
    local pose = placement
    if not pose or not state or state.phase ~= "ACTIVE" or pose.sessionId ~= state.sessionId
        or tonumber(pose.round) ~= tonumber(state.round) or pose.epoch ~= tonumber(state.epoch) then return false end
    local objectOk, object = pcall(function() return be:getObjectByID(pose.vid) end)
    local own = beamjoy_vehicles.getVehicle(pose.vid, true)
    if not objectOk or object ~= pose.vehicle or not own or own.isLocal ~= true or own.veh ~= object then return false end
    if pose.vehicle.froze == "1" then
        local ok, err = pcall(beamjoy_vehicles.setFreeze, pose.vid, false)
        if not ok then cleanupError("release participant hold", err); return false end
    end
    return pose.vehicle.froze == "0"
end

function M.hasPendingReturn(state)
    return placement ~= nil and (not state or
        (placement.sessionId == state.sessionId and placement.round == state.round))
end

function M.abandonReturn()
    if placement then pcall(beamjoy_vehicles.setFreeze, placement.vid, false) end
    placement = nil
end

function M.isReturnVehicleGone()
    if not placement then return true end
    local ok, vehicle = pcall(function() return be:getObjectByID(placement.vid) end)
    local own = beamjoy_vehicles.getVehicle(placement.vid, true)
    return ok and vehicle ~= placement.vehicle and (not own or own.veh ~= placement.vehicle)
end

local function atSavedPose(pose)
    local ok, position, direction, up =
        pcall(beamjoy_vehicles.getVehiclePositionRotation, pose.vehicle)
    if not ok or not position or not direction or not up then return false end
    local function dot(a, b)
        return a.x * b.x + a.y * b.y + a.z * b.z
    end
    local dx, dy, dz = position.x - pose.position.x, position.y - pose.position.y, position.z - pose.position.z
    return dx * dx + dy * dy + dz * dz <= 1
        and dot(direction, pose.direction) >= 0.999 and dot(up, pose.up) >= 0.999
end

-- With no round specified, finish the outstanding placement before releasing
-- its geometry. A RESULTS snapshot can ask about a different, unplaced round.
function M.returnToSavedPosition(state)
    if not M.hasPendingReturn(state) then return true end
    local pose = placement
    local objectOk, object = pcall(function() return be:getObjectByID(pose.vid) end)
    local own = beamjoy_vehicles.getVehicle(pose.vid, true)
    if not objectOk or object ~= pose.vehicle or not own or own.isLocal ~= true or own.veh ~= object then
        return false, status("return_vehicle_unavailable")
    end
    if atSavedPose(pose) then
        if pose.vehicle.froze == "1" then
            local thawed, err = pcall(beamjoy_vehicles.setFreeze, pose.vid, false)
            if not thawed then cleanupError("release participant hold", err); return false, status("return_failed") end
        end
        placement = nil
        return true
    end
    local now = GetCurrentTimeMillis()
    if now < (pose.nextMoveAt or 0) then return false, status("return_pending") end
    pose.nextMoveAt = now + RETURN_MOVE_INTERVAL_MS
    local ok, result = pcall(beamjoy_vehicles.setVehiclePositionRotation,
        pose.vehicle, pose.position, pose.direction, pose.up, { cling = false })
    if not ok or result == false then
        cleanupError("return to saved position", result)
        return false, status("return_failed")
    end
    -- v2.0.1 returns nil. Confirm the live pose, then retry the command at a
    -- bounded interval if the engine has yet to apply it.
    if not atSavedPose(pose) then return false, status("return_pending") end
    if pose.vehicle.froze == "1" then
        local thawed, err = pcall(beamjoy_vehicles.setFreeze, pose.vid, false)
        if not thawed then cleanupError("release participant hold", err); return false, status("return_failed") end
    end
    placement = nil
    return true
end

function M.crossedFinish()
    if not current or not current.route or not current.ready then return false end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.type == beamjoy_vehicles.TYPES.PROP then return false end
    local ok, pos = pcall(function() return own.veh:getPosition() end)
    if not ok or not pos then return false end
    pos = vec3(pos)
    local route = current.route
    local dx, dy = pos.x - route.finish.x, pos.y - route.finish.y
    local progress = (pos.x - route.start.x) * route.forward.x + (pos.y - route.start.y) * route.forward.y
    local lateral = math.abs(dx * route.forward.y - dy * route.forward.x)
    return progress >= (route.finishProgress or route.length - 3) and progress <= route.length + 5
        and lateral <= route.finishWidth / 2 + 2
        and math.abs(pos.z - route.finish.z) <= (route.finishHeight or 25)
end
function M.getProgressSnapshot()
    if not current or not current.route or not current.ready then return nil end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.veh.jbeam == beamjoy_vehicles.WALKING
        or own.type == beamjoy_vehicles.TYPES.PROP then return nil end
    local ok, pos = pcall(function() return own.veh:getPosition() end)
    if not ok or not pos then return nil end
    local route = current.route
    local finishLine = route.finishProgress or route.length
    if not finiteNumber(finishLine) or finishLine <= 0
        or type(route.start) ~= "table" or type(route.forward) ~= "table"
        or not finiteNumber(route.start.x) or not finiteNumber(route.start.y)
        or not finiteNumber(route.forward.x) or not finiteNumber(route.forward.y) then
        return nil
    end
    local px, py = tonumber(pos.x), tonumber(pos.y)
    if not finiteNumber(px) or not finiteNumber(py) then return nil end
    local raw = (px - route.start.x) * route.forward.x + (py - route.start.y) * route.forward.y
    if not finiteNumber(raw) then return nil end
    return {
        progress = math.max(0, math.min(1, raw / finishLine)),
        distanceToFinish = math.max(0, finishLine - raw),
    }
end
function M.stop()
    activeDiagnosticScopeKey = nil
    clearPendingSince()
    return cleanup()
end
local function copyPoint(point)
    if type(point) ~= "table" then return nil end
    return { x = point.x, y = point.y, z = point.z }
end
function M.getRouteSnapshot()
    local record = current
    local route = record and record.route
    if not record or not record.ready or type(route) ~= "table" then return nil end
    local snapshot = {
        trackId = record.trackId,
        sessionId = record.sessionId,
        start = copyPoint(route.start),
        finish = copyPoint(route.finish),
        forward = type(route.forward) == "table" and { x = route.forward.x, y = route.forward.y } or nil,
        length = route.length,
        finishWidth = route.finishWidth,
        finishHeight = route.finishHeight or 25,
        spawns = {},
    }
    if not snapshot.start or not snapshot.finish or not snapshot.forward then return nil end
    for i, spawn in ipairs(route.spawns or {}) do
        snapshot.spawns[i] = copyPoint(spawn)
        if not snapshot.spawns[i] then return nil end
    end
    return snapshot
end
function M.isTrackReady(state)
    return current ~= nil and current.ready == true and state.active == true
        and current.sessionId == state.sessionId and current.trackId == state.trackId
        and current.offsetX == state.offsetX and (current.round == 0 or current.round == state.round)
end

function M.needsCleanup(state)
    return current ~= nil and (state.cleanupTrack or not M.isTrackReady(state))
end
function M.updateProps(state)
    local input = type(state) == "table" and state or {}
    local scope = {
        sessionId = input.sessionId,
        round = input.round,
        epoch = input.epoch,
        poolGeneration = input.poolGeneration or input.generation,
    }
    local scopeKey = diagnosticKey(scope.sessionId, scope.round, scope.epoch, scope.poolGeneration)
    if activeDiagnosticScopeKey ~= scopeKey then clearPendingSince() end
    activeDiagnosticScopeKey, activeDiagnosticScope = scopeKey, scope
    local ok, result = updatePropsImpl(input)
    if ok ~= false or type(result) ~= "table" or result.code ~= "prop_sync_pending" then
        clearPendingSince(scopeKey)
    end
    activeDiagnosticScope = nil
    return ok, result
end
function M.isPoolReleased(state)
    if not current or type(state) ~= "table" or current.sessionId ~= state.sessionId
        or current.propsRound ~= state.round or current.propsEpoch ~= tonumber(state.epoch)
        or state.phase ~= "ACTIVE" then return false end
    return beamjoy_avalanchePropPool.poolInitiallyReleased(current)
end
function M.isSpawningProp(model, config)
    return beamjoy_avalanchePropPool.isSpawningProp(current, model, config)
end

function M.isOwnedProp(vid, model)
    return beamjoy_avalanchePropPool.isOwnedProp(current, vid, model)
end

function M.poolReplicasReady(state)
    return beamjoy_avalanchePropPool.poolReplicasReady(state)
end

function M.getActiveOwnedProp(state, vehicleId)
    return beamjoy_avalanchePropPool.getActiveOwnedProp(current, state, vehicleId)
end

-- === Prefab loading & track readiness ===
function M.apply(state)
    local id = type(state) == "table" and state.active and state.trackId
    local session = type(state) == "table" and state.sessionId
    if current then
        if not M.isTrackReady(state) then return false, status("cleanup_failed") end
        current.round = state.round
        if type(state.propProfiles) == "table" and type(state.propProfiles[state.trackId]) == "table" then
            current.propProfile = state.propProfiles[state.trackId]
        end
        current.propGhostSec = tonumber(state.propGhostSec) or 3
        return true
    end
    local offsetX = state.offsetX
    if offsetX ~= 0 and offsetX ~= 2600 then return false, status("unsupported_track_geometry") end
    if type(id) ~= "string" or #id < 1 or #id > 64 or id:find("..", 1, true)
        or id:find("/", 1, true) or id:find("\\", 1, true) or not id:match("^[A-Za-z0-9 _%-]+$") then
        return false, status("invalid_track_id")
    end
    local trackName = "beamjoy-avalanche-" .. tostring(session)
    local art = "art/" .. id
    local mapOk, map = pcall(function() return getCurrentLevelIdentifier and getCurrentLevelIdentifier() end)
    if not mapOk or type(map) ~= "string" or map == "" then return false, status("map_unavailable") end
    if type(state.map) ~= "string" or state.map == "" then return false, status("map_unavailable") end
    if state.map ~= map then return false, status("wrong_map") end
    local ok, trackData = pcall(jsonReadFile, art .. ".json")
    if not ok or not trackData then return false, status("content_unavailable") end
    if not buildLinearRoute(trackData) then return false, status("unsupported_track_geometry") end
    if offsetX ~= 0 then
        local layout = trackData.beamjoyLayout
        if type(layout) ~= "table" or type(layout.spawns) ~= "table" or type(layout.finish) ~= "table"
            or not finiteNumber(layout.finish.x) then return false, status("unsupported_track_geometry") end
        for _, spawn in ipairs(layout.spawns) do
            if type(spawn) ~= "table" or not finiteNumber(spawn.x) then return false, status("unsupported_track_geometry") end
            spawn.x = spawn.x + offsetX
        end
        -- TrackBuilder's horizontal coordinates are quarter-scale. The layout uses world metres.
        trackData.subTrackPositions[1].x = trackData.subTrackPositions[1].x + offsetX / 4
        layout.finish.x = layout.finish.x + offsetX
    end
    local builder = extensions and extensions.util_trackBuilder_splineTrack
    if not builder and extensions and type(extensions.load) == "function" then
        pcall(extensions.load, "util_trackBuilder_splineTrack")
        builder = extensions.util_trackBuilder_splineTrack
    end
    if not builder or type(builder.load) ~= "function" or type(builder.removeTrack) ~= "function" then
        return false, status("builder_unavailable")
    end
    local profile = type(state.propProfiles) == "table" and state.propProfiles[id] or nil
    local record = { trackId = id, sessionId = session, trackName = trackName, builder = builder,
        offsetX = offsetX, round = state.round, epoch = state.epoch,
        propsEpoch = tonumber(state.epoch) or tonumber(state.round) or 0, propProfile = profile,
        propGhostSec = tonumber(state.propGhostSec) or 3 }
    current = record
    local loaded, result = pcall(builder.load, trackData, true, nil, nil, true, false)
    if not loaded or result == false then return false, status("track_load_failed") end
    local measured, route = pcall(routeFromBuilder, builder)
    record.route = measured and route or nil
    if not record.route then return false, status("unsupported_track_geometry") end
    if not applyLayout(record.route, trackData.beamjoyLayout) then
        return false, status("unsupported_track_geometry")
    end
    record.prefabSpawned = true
    local spawned, result = pcall(spawnPrefab, trackName, art .. ".prefab.json",
        tostring(offsetX) .. " 0 0", "0 0 1", "1 1 1")
    if not spawned or result == nil or result == false then return false, status("prefab_spawn_failed") end
    if offsetX ~= 0 then
        local checked, correct = pcall(prefabTriggersMatch, id, offsetX)
        if not checked or not correct then return false, status("prefab_spawn_failed") end
    end
    local padSpec, padErr = choosePadSpec(record.route, offsetX, id)
    if not padSpec then return false, status(padErr or "pad_candidate_unavailable") end
    local padMesh, meshErr = createPadMesh(padSpec)
    if not padMesh then return false, status(meshErr or "pad_candidate_unavailable") end
    record.padSpec = padSpec
    record.padMesh = padMesh
    record.ready = true
    return true
end
return M
