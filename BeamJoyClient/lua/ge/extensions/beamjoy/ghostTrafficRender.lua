-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local FRAME = 1 / 5
local VISIBLE, RAY_DISTANCE, NEAR_RAY_DISTANCE = 475, 160, 70
local LIGHT_DISTANCE, MAX_LIGHTS = 100, 8
local MAX_IDLE_PER_SHAPE = 4
local DEFAULT_BRIGHTNESS = 0.7
local lampBrightness = DEFAULT_BRIGHTNESS
local tracks, objects, pools, hidden, shells = {}, {}, {}, {}, {}
local lights, lightEnabled = {}, {}
local lightState, lightStateAt = nil, -1
local time, snapshotTime = 0, 0
local frameNo = 0
local transform, right, forward, up, position
local paints = {
    { 0.80, 0.79, 0.76, 20 }, -- white
    { 0.55, 0.57, 0.60, 15 }, -- silver
    { 0.24, 0.25, 0.27, 13 }, -- dark gray
    { 0.065, 0.069, 0.074, 12 }, -- black
    { 0.15, 0.16, 0.17, 10 }, -- charcoal
    { 0.12, 0.19, 0.32, 5 }, -- navy
    { 0.32, 0.12, 0.15, 4 }, -- burgundy
    { 0.57, 0.51, 0.40, 4 }, -- champagne
    { 0.18, 0.27, 0.21, 3 }, -- dark green
    { 0.29, 0.40, 0.50, 3 }, -- muted blue
    { 0.58, 0.15, 0.13, 3 }, -- red
    { 0.33, 0.23, 0.18, 2 }, -- brown
    { 0.69, 0.66, 0.57, 2 }, -- ivory
    { 0.22, 0.37, 0.38, 2 }, -- slate teal
    { 0.62, 0.30, 0.15, 1 }, -- burnt orange
    { 0.43, 0.45, 0.44, 1 }, -- stone gray
}
local AX, HW, PITCH_MAX, BANK_MAX = 1.35, 0.78, 0.6, 4

local function pickPaint(id)
    local roll = (id * 25173 % 65521) % 100
    for idx, paint in ipairs(paints) do
        if roll < paint[4] then return paint, idx end
        roll = roll - paint[4]
    end
end

local function mix(a, b, t)
    return a + (b - a) * t
end

local function tangent(p, span, ux, uy, length)
    local angle = math.rad(p.yaw)
    local hx, hy = math.sin(angle), math.cos(angle)
    local alignment = hx * ux + hy * uy
    if alignment <= 0 then return 0, 0 end
    local travel = math.min(math.max(0, p.speed) * span, 1.5 * length)
    local along = alignment * travel
    local lateral = math.max(-0.35 * length, math.min(0.35 * length, (hx * uy - hy * ux) * travel))
    -- The capped forward components keep the cubic monotone along the chord.
    return ux * along + uy * lateral, uy * along - ux * lateral
end

local function poseValues(track)
    local elapsed = time - track.at
    local target = track.target
    local span = track.span or FRAME
    local factor = math.max(0, math.min(1, elapsed / span))
    local start = track.start
    local yaw = start.yaw + ((target.yaw - start.yaw + 180) % 360 - 180) * factor
    local angle = math.rad(yaw)
    local hx, hy = math.sin(angle), math.cos(angle)
    local over = math.min(0.35, math.max(0, elapsed - span))
    local fade = math.max(0, over - 0.15)
    local extra = (over - fade * fade / 0.4) * target.speed
    local x, y = target.x, target.y
    if factor < 1 and track.startTX then
        local smooth = factor * factor * (3 - 2 * factor)
        local startWeight = factor * (1 - factor) ^ 2
        local targetWeight = -factor * factor * (1 - factor)
        x = mix(start.x, x, smooth) + startWeight * track.startTX + targetWeight * track.targetTX
        y = mix(start.y, y, smooth) + startWeight * track.startTY + targetWeight * track.targetTY
    end
    return x + hx * extra, y + hy * extra, yaw, target.speed, target.cfgIdx, hx, hy
end

local function pose(track)
    local x, y, yaw, speed, cfgIdx = poseValues(track)
    return { x = x, y = y, yaw = yaw, speed = speed, cfgIdx = cfgIdx }
end

local function release(id)
    local slot = objects[id]
    if slot then
        slot.object:setHidden(true)
        table.insert(pools[slot.shape], slot.object)
        objects[id] = nil
    end
end

local function trimPools()
    for _, pool in pairs(pools) do
        if #pool > MAX_IDLE_PER_SHAPE then
            local object = table.remove(pool)
            pcall(function() object:delete() end)
            return
        end
    end
end

local function receive(rows)
    local nextTracks = {}
    snapshotTime = time
    for _, row in ipairs(rows) do
        local id = row[1]
        local target = { x = row[2] / 10, y = row[3] / 10, yaw = row[4], speed = row[5] / 10, cfgIdx = row[6] }
        local previous = tracks[id]
        local measured = previous and (time - previous.at) or FRAME
        if not (measured > 0.01 and measured < 2.0) then measured = FRAME end
        measured = math.max(0.12, math.min(0.45, measured))
        local span = (previous and previous.span or FRAME) * 0.6 + measured * 0.4
        local track, start = previous, target
        if previous then
            local x, y, yaw, speed = poseValues(previous)
            local dx, dy = target.x - x, target.y - y
            if dx * dx + dy * dy <= 25 * 25 then
                start = { x = x, y = y, yaw = yaw, speed = speed }
            else
                track = {}
            end
        end
        track = track or {}
        track.start, track.target, track.at, track.span = start, target, time, span
        local dx, dy = target.x - start.x, target.y - start.y
        local length = math.sqrt(dx * dx + dy * dy)
        if length > 0 then
            local ux, uy = dx / length, dy / length
            track.startTX, track.startTY = tangent(start, span, ux, uy, length)
            track.targetTX, track.targetTY = tangent(target, span, ux, uy, length)
        else
            track.startTX = nil
        end
        nextTracks[id] = track
    end
    for id in pairs(tracks) do
        if not nextTracks[id] then release(id) end
    end
    tracks = nextTracks
end

local function acquire(id, shape)
    local pool = pools[shape] or {}
    pools[shape] = pool
    local object = table.remove(pool)
    local isNew = not object
    if not object then
        object = createObject("TSStatic")
        object:setField("shapeName", 0, shape)
        object:setField("collisionType", 0, "None")
        object:setField("decalType", 0, "None")
        object.canSave = false
        object.dynamic = true
        object.useInstanceRenderData = true
    end
    if isNew then
        object:registerObject("")
        local group = scenetree.findObject("MissionCleanup")
        if group then group:addObject(object) end
    end
    if ColorF then
        local rgb = pickPaint(id)
        local color = ColorF(rgb[1], rgb[2], rgb[3], 1):asLinear4F()
        object.instanceColor, object.instanceColor1, object.instanceColor2 = color, color, color
        if not isNew and object.updateInstanceRenderData then
            object:updateInstanceRenderData()
        end
    end
    local slot = { object = object, shape = shape, hidden = true }
    objects[id] = slot
    return slot
end

local function place(object, x, y, z, hx, hy, pitch, roll)
    if not transform then
        transform = MatrixF(true)
        right, forward, up, position = vec3(0, 0, 0), vec3(0, 0, 0), vec3(0, 0, 1), vec3(0, 0, 0)
    end
    pitch, roll = pitch or 0, roll or 0
    local fl = math.sqrt(1 + pitch * pitch)
    local fx, fy, fz = hx / fl, hy / fl, pitch / fl
    local rl = math.sqrt(1 + roll * roll)
    local rx, ry, rz = hy / rl, -hx / rl, roll / rl
    local ux = ry * fz - rz * fy
    local uy = rz * fx - rx * fz
    local uz = rx * fy - ry * fx
    local ul = math.sqrt(ux * ux + uy * uy + uz * uz)
    if ul > 1e-6 then
        ux, uy, uz = ux / ul, uy / ul, uz / ul
    else
        ux, uy, uz = 0, 0, 1
    end
    forward.x, forward.y, forward.z = fx, fy, fz
    up.x, up.y, up.z = ux, uy, uz
    right.x = fy * uz - fz * uy
    right.y = fz * ux - fx * uz
    right.z = fx * uy - fy * ux
    position.x, position.y, position.z = x, y, z
    transform:setColumn(0, right)
    transform:setColumn(1, forward)
    transform:setColumn(2, up)
    transform:setColumn(3, position)
    object:setTransform(transform)
end

local function filterHighCorner(z, adjacent1, adjacent2, opposite)
    if z > math.max(adjacent1, adjacent2, opposite) + 0.35 then
        -- The other three corners define the expected height on a graded or banked road.
        local expected = adjacent1 + adjacent2 - opposite
        if z > expected + 0.35 then return expected end
    end
    return z
end

local function sampleNearPose(x, y, edgeZ, hx, hy)
    if not roads.surface then return nil end
    if roads.getRayBudget and roads.getRayBudget() < 8 then return nil end
    local fx, fy = hx * AX, hy * AX
    local rx, ry = hy * HW, -hx * HW
    local zfl = roads.surface(x + fx - rx, y + fy - ry, edgeZ)
    local zfr = roads.surface(x + fx + rx, y + fy + ry, edgeZ)
    local zrl = roads.surface(x - fx - rx, y - fy - ry, edgeZ)
    local zrr = roads.surface(x - fx + rx, y - fy + ry, edgeZ)
    if not (zfl and zfr and zrl and zrr) then return nil end
    zfl, zfr, zrl, zrr = filterHighCorner(zfl, zfr, zrl, zrr), filterHighCorner(zfr, zfl, zrr, zrl),
        filterHighCorner(zrl, zfl, zrr, zfr), filterHighCorner(zrr, zfr, zrl, zfl)
    local z = (zfl + zfr + zrl + zrr) * 0.25
    local fr, rr = zfr - zfl, zrr - zrl
    local bankOK = math.abs(fr - rr) < 0.2 + 0.15 * math.abs(fr)
    local pt = ((zfl + zfr) - (zrl + zrr)) / (4 * AX)
    local rt = ((zfr + zrr) - (zfl + zrl)) / (4 * HW)
    return z, pt, rt, bankOK and BANK_MAX or 0.5
end

local function updateLights(nearby)
    local count = nearby and #nearby or 0
    for i = 1, count do
        local car = nearby[i]
        local light = lights[i]
        if not light then
            light = createObject("SpotLight")
            light.canSave = false
            light:setField("castShadows", 0, "false")
            light:setField("range", 0, "24")
            light:setField("innerAngle", 0, "25")
            light:setField("outerAngle", 0, "60")
            light:setField("brightness", 0, tostring(lampBrightness))
            light:registerObject("")
            local group = scenetree.findObject("MissionCleanup")
            if group then group:addObject(light) end
            lights[i] = light
        end
        local direction = vec3(car.hx, car.hy, -0.05):normalized()
        local q = quatFromDir(direction, vec3(0, 0, 1))
        light:setPosRot(car.x + car.hx * 2, car.y + car.hy * 2, car.z + 0.65, q.x, q.y, q.z, q.w)
        if not lightEnabled[i] then
            light:setField("isEnabled", 0, "true")
            lightEnabled[i] = true
        end
    end
    for i = count + 1, #lights do
        if lightEnabled[i] then
            lights[i]:setField("isEnabled", 0, "false")
            lightEnabled[i] = false
        end
    end
end

local function roadValues(track, id, x, y, hx, hy, near)
    local edge = track.roadEdge
    if edge then
        local dx, dy = x - track.roadX, y - track.roadY
        local dist2 = dx * dx + dy * dy
        local dot = hx * track.roadHx + hy * track.roadHy
        local projectedS = track.roadS + dx * edge.dx + dy * edge.dy
        if projectedS >= 0 and projectedS <= edge.length and ((dist2 < 0.25 and dot > 0.995)
            or (not near and (frameNo + id) % 3 ~= 0 and dist2 < 4.0 and dot > 0.985)) then
            local offset = (dx * hx + dy * hy) * track.roadSlope
            return edge, track.roadS, track.roadLane, track.roadZ + offset, track.roadSlope, offset
        end
    end
    local s, lane
    edge, s, lane = roads.closest(x, y, hx, hy, 12)
    if track.roadEdge ~= edge then track.nearZ = nil end
    track.roadEdge, track.roadProfOk = edge, false
    if not edge then return end
    local _, _, z = roads.point(edge, s, lane)
    local slope = edge.dz or (edge.length > 0 and (edge.b.z - edge.a.z) / edge.length or 0)
    track.roadS, track.roadLane = s, lane
    track.roadX, track.roadY, track.roadHx, track.roadHy = x, y, hx, hy
    track.roadZ, track.roadSlope = z, slope
    return edge, s, lane, z, slope, 0
end

local function profileValues(track, edge, s, lane)
    if track.roadProfOk then return track.roadProfZ, track.roadProfRoll end
    local budget = roads.getRayBudget and roads.getRayBudget()
    local z, roll = roads.profile(edge, s, lane)
    -- A profile may spend up to six rays. Retry samples that may have exhausted the budget.
    if not budget or budget >= 6 or (budget >= 3 and roads.getRayBudget() > 0) then
        track.roadProfZ, track.roadProfRoll, track.roadProfOk = z, roll, true
    end
    return z, roll
end

local function cameraForwardXY()
    local direction = getCameraForward()
    if direction then return direction.x, direction.y end
end

local function update(dt, camera, shapes)
    frameNo = frameNo + 1
    time = time + dt
    if not camera or not shapes then return trimPools() end
    if time - lightStateAt >= 0.5 then
        lightState = core_environment and core_environment.getLightState and core_environment.getLightState()
        lightStateAt = time
    end
    local nearby = lightState and lightState.isNight and {} or nil
    local worstSlot, worstD2
    local cfx, cfy
    if getCameraForward then
        local ok, x, y = pcall(cameraForwardXY)
        if ok and type(x) == "number" and type(y) == "number" then
            local length2 = x * x + y * y
            if length2 > 1e-12 and length2 < math.huge then
                local length = math.sqrt(length2)
                cfx, cfy = x / length, y / length
            end
        end
    end
    local function drawCar(id, x, y, z, hx, hy, useProfile, cfgIdx, speed)
        local dx, dy = x - camera.x, y - camera.y
        local d2 = dx * dx + dy * dy
        local index = cfgIdx and cfgIdx > 0 and cfgIdx or 1
        local shape = type(shapes) == "string" and shapes or shapes[index] or shapes.default
        if not shape or hidden[id] or d2 > VISIBLE ^ 2 then
            release(id)
            return
        end
        local behind = cfx and d2 > 30 * 30 and dx * cfx + dy * cfy < -0.25 * math.sqrt(d2)
        local pt, rt = 0, 0
        local track = tracks[id]
        local slot = objects[id]
        local skipTransform
        if behind then
            if d2 > 80 * 80 or (z == nil and (not track or track.z == nil)) then
                release(id)
                return
            end
            skipTransform = slot and slot.shape == shape and (slot.speed == nil) == (speed == nil)
                and (frameNo + id) % 2 == 1
            if z == nil then
                local advance = (x - track.zX) * track.zHx + (y - track.zY) * track.zHy
                z = track.z + track.pitch * advance
                pt, rt = track.pitch, track.roll
            end
        end
        if z == nil then
            local near = d2 < NEAR_RAY_DISTANCE ^ 2
            local edge, s, lane, edgeZ, slope, offset = roadValues(track, id, x, y, hx, hy, near)
            if not edge then
                release(id)
                return
            end
            local rmax = 0.5
            if useProfile and near then
                local nz, npt, nrt, nrmax
                if track and track.nearZ ~= nil and (track.nearEdge ~= edge or math.abs(track.nearZ - edgeZ) > 1.5) then
                    track.nearZ = nil
                end
                if track and track.nearZ ~= nil then
                    local dx, dy = x - track.nearX, y - track.nearY
                    local dist2 = dx * dx + dy * dy
                    local dot = hx * track.nearHx + hy * track.nearHy
                    local rayHalf = (frameNo + id) % 2 == 1
                    if (dist2 < 0.25 and dot > 0.995) or (rayHalf and dist2 < 9 and dot > 0.97) then
                        nz, npt, nrt, nrmax = track.nearZ, track.nearPt, track.nearRt, track.nearRmax
                    end
                end
                if nz == nil then
                    nz, npt, nrt, nrmax = sampleNearPose(x, y, edgeZ, hx, hy)
                    if track and nz ~= nil then
                        track.nearX, track.nearY, track.nearHx, track.nearHy = x, y, hx, hy
                        track.nearZ, track.nearPt, track.nearRt, track.nearRmax = nz, npt, nrt, nrmax
                        track.nearEdge = edge
                    end
                end
                if nz then
                    z, pt, rt, rmax = nz, npt, nrt, nrmax
                else
                    local pz, prl = profileValues(track, edge, s, lane)
                    z, pt, rt, rmax = pz + offset, slope, prl or 0, BANK_MAX
                end
            elseif useProfile and d2 <= RAY_DISTANCE ^ 2 then
                local pz, prl = profileValues(track, edge, s, lane)
                z, pt, rt, rmax = pz + offset, slope, prl or 0, BANK_MAX
            else
                z, pt, rt = edgeZ, slope, 0
            end
            if pt ~= pt then pt = 0 end
            if rt ~= rt then rt = 0 end
            pt = math.max(-PITCH_MAX, math.min(PITCH_MAX, pt))
            rt = math.max(-rmax, math.min(rmax, rt))
            if track then
                z = track.z and mix(track.z, z, math.min(1, dt * 12)) or z
                pt = track.pitch and mix(track.pitch, pt, math.min(1, dt * 10)) or pt
                rt = track.roll and mix(track.roll, rt, math.min(1, dt * 10)) or rt
                track.z, track.pitch, track.roll = z, pt, rt
                track.zX, track.zY, track.zHx, track.zHy = x, y, hx, hy
            end
        elseif not useProfile and track then
            if track.pitch and math.abs(track.pitch) < math.huge then pt = track.pitch end
            if track.roll and math.abs(track.roll) < math.huge then rt = track.roll end
        end
        if slot and slot.shape ~= shape then
            release(id)
            slot = nil
        end
        slot = slot or acquire(id, shape)
        if skipTransform then
            x, y, z, hx, hy = slot.x, slot.y, slot.z, slot.hx, slot.hy
        else
            place(slot.object, x, y, z, hx, hy, pt, rt)
            slot.x, slot.y, slot.z, slot.hx, slot.hy = x, y, z, hx, hy
        end
        slot.speed, slot.frame = speed, frameNo
        if slot.hidden ~= false then
            slot.object:setHidden(false)
            slot.hidden = false
        end
        if nearby and d2 <= LIGHT_DISTANCE ^ 2 then
            local car
            if #nearby == MAX_LIGHTS then
                if d2 >= worstD2 then return end
                car = table.remove(nearby, worstSlot)
            else
                car = {}
            end
            car.x, car.y, car.z, car.hx, car.hy, car.d2 = x, y, z, hx, hy, d2
            nearby[#nearby + 1] = car
            if #nearby == MAX_LIGHTS then
                worstSlot, worstD2 = 1, nearby[1].d2
                -- Evict the latest candidate among ties to keep the first cars visited.
                for i = 2, MAX_LIGHTS do
                    if nearby[i].d2 >= worstD2 then worstSlot, worstD2 = i, nearby[i].d2 end
                end
            end
        end
    end
    for id, track in pairs(tracks) do
        local shell = shells[id]
        if shell and not hidden[id] then
            drawCar(id, shell.x, shell.y, shell.z, shell.hx, shell.hy, false, shell.cfgIdx or track.target.cfgIdx)
        elseif hidden[id] or time - snapshotTime > 5 then
            release(id)
        else
            local x, y, _, speed, cfgIdx, hx, hy = poseValues(track)
            drawCar(id, x, y, nil, hx, hy, true, cfgIdx, speed)
        end
    end
    for id, shell in pairs(shells) do
        if not tracks[id] and not hidden[id] then
            drawCar(id, shell.x, shell.y, shell.z, shell.hx, shell.hy, false, shell.cfgIdx)
        end
    end
    if (nearby and #nearby > 0) or #lights > 0 then updateLights(nearby) end
    trimPools()
end

function M.setSettings(settings)
    local s = settings or {}
    VISIBLE = math.max(300, (s.ghostSpawnRadius or 340) + 135)
    LIGHT_DISTANCE = s.ghostLampDist or 100
    local brightness = DEFAULT_BRIGHTNESS * ((s.ghostLampScale or 25) / 25)
    if brightness == lampBrightness then return end
    lampBrightness = brightness
    for _, light in ipairs(lights) do light:setField("brightness", 0, tostring(lampBrightness)) end
end

local function reset()
    for _, slot in pairs(objects) do slot.object:delete() end
    for _, pool in pairs(pools) do
        for _, object in ipairs(pool) do object:delete() end
    end
    for _, light in ipairs(lights) do light:delete() end
    tracks, objects, pools, hidden, shells = {}, {}, {}, {}, {}
    lights, lightEnabled = {}, {}
    time, snapshotTime = 0, 0
    frameNo = 0
    lightState, lightStateAt = nil, -1
end

M.update = update
M.pickPaint = pickPaint
M.receive = receive
M.reset = reset
M.hideGhost = function(id) hidden[id] = true; shells[id] = nil; release(id) end
M.showGhost = function(id, p, immediateExtrapolate)
    hidden[id] = nil
    shells[id] = nil
    if p then
        local span = immediateExtrapolate and FRAME or nil
        tracks[id] = { start = p, target = p, at = time - (span or 0), span = span }
    end
end
M.setShell = function(id, x, y, z, hx, hy, cfgIdx)
    if x == nil then
        shells[id] = nil
        return
    end
    shells[id] = { x = x, y = y, z = z, hx = hx, hy = hy, cfgIdx = cfgIdx }
end
M.getPose = function(id) return tracks[id] and pose(tracks[id]) or nil end
M.getHandoffPose = function(id)
    local slot = objects[id]
    if slot and slot.frame == frameNo and slot.speed then
        return slot.x, slot.y, slot.z, slot.hx, slot.hy, slot.speed
    end
end
M.nearby = function(pos, radius)
    local found = {}
    if time - snapshotTime > 5 then return found end
    for id, track in pairs(tracks) do
        if not hidden[id] then
            local x, y, yaw, speed, cfgIdx = poseValues(track)
            local dx, dy = x - pos.x, y - pos.y
            local d2 = dx ^ 2 + dy ^ 2
            if d2 < radius ^ 2 then
                local p = { x = x, y = y, yaw = yaw, speed = speed, cfgIdx = cfgIdx }
                found[#found + 1] = { id = id, pose = p, distance = d2 }
            end
        end
    end
    return found
end
return M
