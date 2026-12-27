-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local FRAME = 1 / 5
local VISIBLE, RAY_DISTANCE, NEAR_RAY_DISTANCE = 475, 160, 70
local LIGHT_DISTANCE, MAX_LIGHTS = 100, 8
local DEFAULT_BRIGHTNESS = 0.7
local lampBrightness = DEFAULT_BRIGHTNESS
local tracks, objects, pools, hidden, shells = {}, {}, {}, {}, {}
local lights = {}
local time, snapshotTime = 0, 0
local frameNo = 0
local transform, right, forward, up, position
local paints = { {0.72, 0.74, 0.76}, {0.28, 0.38, 0.55}, {0.64, 0.26, 0.20}, {0.30, 0.32, 0.33} }
local AX, HW, PITCH_MAX, BANK_MAX = 1.35, 0.78, 0.6, 4

local function mix(a, b, t)
    return a + (b - a) * t
end

local function pose(track)
    local elapsed = time - track.at
    local target = track.target
    local span = track.span or FRAME
    local factor = math.max(0, math.min(1, elapsed / span))
    local start = track.start
    local yaw = start.yaw + ((target.yaw - start.yaw + 180) % 360 - 180) * factor
    local angle = math.rad(yaw)
    local over = math.min(0.35, math.max(0, elapsed - span))
    local fade = math.max(0, over - 0.15)
    local extra = (over - fade * fade / 0.4) * target.speed
    return {
        x = mix(start.x, target.x, factor) + math.sin(angle) * extra,
        y = mix(start.y, target.y, factor) + math.cos(angle) * extra,
        yaw = yaw, speed = target.speed,
        cfgIdx = target.cfgIdx,
    }
end

local function release(id)
    local slot = objects[id]
    if slot then
        slot.object:setHidden(true)
        table.insert(pools[slot.shape], slot.object)
        objects[id] = nil
    end
end

local function receive(rows)
    local nextTracks = {}
    snapshotTime = time
    for _, row in ipairs(rows) do
        local id = row[1]
        local target = { x = row[2] / 10, y = row[3] / 10, yaw = row[4], speed = row[5] / 10, cfgIdx = row[6] }
        local previous = tracks[id]
        local start = previous and pose(previous) or target
        local dx, dy = target.x - start.x, target.y - start.y
        if dx * dx + dy * dy > 25 * 25 then start = target end
        local measured = previous and (time - previous.at) or FRAME
        if not (measured > 0.01 and measured < 2.0) then measured = FRAME end
        measured = math.max(0.12, math.min(0.45, measured))
        local span = (previous and previous.span or FRAME) * 0.6 + measured * 0.4
        nextTracks[id] = {
            target = target,
            start = start,
            at = time,
            span = span,
            z = previous and previous.z,
            pitch = previous and previous.pitch,
            roll = previous and previous.roll,
            nearX = previous and previous.nearX,
            nearY = previous and previous.nearY,
            nearHx = previous and previous.nearHx,
            nearHy = previous and previous.nearHy,
            nearZ = previous and previous.nearZ,
            nearPt = previous and previous.nearPt,
            nearRt = previous and previous.nearRt,
            nearRmax = previous and previous.nearRmax,
        }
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
        local rgb = paints[id % #paints + 1]
        local color = ColorF(rgb[1], rgb[2], rgb[3], 1):asLinear4F()
        object.instanceColor, object.instanceColor1, object.instanceColor2 = color, color, color
        if not isNew and object.updateInstanceRenderData then
            object:updateInstanceRenderData()
        end
    end
    objects[id] = { object = object, shape = shape }
    return object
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
    table.sort(nearby, function(a, b) return a.d2 < b.d2 end)
    local count = math.min(#nearby, MAX_LIGHTS)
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
        light:setField("isEnabled", 0, "true")
    end
    for i = count + 1, #lights do lights[i]:setField("isEnabled", 0, "false") end
end

local function update(dt, camera, shapes)
    frameNo = frameNo + 1
    time = time + dt
    if not camera or not shapes then return end
    local lightState = core_environment and core_environment.getLightState and core_environment.getLightState()
    local nearby = {}
    local rendered = {}
    local function drawCar(id, x, y, z, hx, hy, useProfile, cfgIdx)
        rendered[id] = true
        local d2 = (x - camera.x) ^ 2 + (y - camera.y) ^ 2
        local index = cfgIdx and cfgIdx > 0 and cfgIdx or 1
        local shape = type(shapes) == "string" and shapes or shapes[index] or shapes.default
        if not shape or hidden[id] or d2 > VISIBLE ^ 2 then
            release(id)
            return
        end
        local pt, rt = 0, 0
        local track = tracks[id]
        if z == nil then
            local edge, s, lane = roads.closest(x, y, hx, hy, 12)
            if not edge then
                release(id)
                return
            end
            local _, _, edgeZ = roads.point(edge, s, lane)
            local slope = edge.dz or (edge.length > 0 and (edge.b.z - edge.a.z) / edge.length or 0)
            local rmax = 0.5
            if useProfile and d2 < NEAR_RAY_DISTANCE ^ 2 then
                local nz, npt, nrt, nrmax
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
                    end
                end
                if nz then
                    z, pt, rt, rmax = nz, npt, nrt, nrmax
                else
                    local pz, prl = roads.profile(edge, s, lane)
                    z, pt, rt, rmax = pz, slope, prl or 0, BANK_MAX
                end
            elseif useProfile and d2 <= RAY_DISTANCE ^ 2 then
                local pz, prl = roads.profile(edge, s, lane)
                z, pt, rt, rmax = pz, slope, prl or 0, BANK_MAX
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
            end
        elseif not useProfile and track then
            if track.pitch and math.abs(track.pitch) < math.huge then pt = track.pitch end
            if track.roll and math.abs(track.roll) < math.huge then rt = track.roll end
        end
        local slot = objects[id]
        if slot and slot.shape ~= shape then
            release(id)
            slot = nil
        end
        local object = slot and slot.object or acquire(id, shape)
        place(object, x, y, z, hx, hy, pt, rt)
        object:setHidden(false)
        if lightState and lightState.isNight and d2 <= LIGHT_DISTANCE ^ 2 then
            nearby[#nearby + 1] = { x = x, y = y, z = z, hx = hx, hy = hy, d2 = d2 }
        end
    end
    for id, track in pairs(tracks) do
        local shell = shells[id]
        if shell and not hidden[id] then
            drawCar(id, shell.x, shell.y, shell.z, shell.hx, shell.hy, false, shell.cfgIdx or track.target.cfgIdx)
        elseif hidden[id] or time - snapshotTime > 5 then
            release(id)
        else
            local p = pose(track)
            local angle = math.rad(p.yaw)
            drawCar(id, p.x, p.y, nil, math.sin(angle), math.cos(angle), true, p.cfgIdx)
        end
    end
    for id, shell in pairs(shells) do
        if not rendered[id] and not hidden[id] then
            drawCar(id, shell.x, shell.y, shell.z, shell.hx, shell.hy, false, shell.cfgIdx)
        end
    end
    if #nearby > 0 or #lights > 0 then updateLights(nearby) end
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
    lights = {}
    time, snapshotTime = 0, 0
    frameNo = 0
end

M.update = update
M.receive = receive
M.reset = reset
M.hideGhost = function(id) hidden[id] = true; shells[id] = nil; release(id) end
M.showGhost = function(id, p)
    hidden[id] = nil
    shells[id] = nil
    if p then tracks[id] = { start = p, target = p, at = time } end
end
M.setShell = function(id, x, y, z, hx, hy, cfgIdx)
    if x == nil then
        shells[id] = nil
        return
    end
    shells[id] = { x = x, y = y, z = z, hx = hx, hy = hy, cfgIdx = cfgIdx }
end
M.getPose = function(id) return tracks[id] and pose(tracks[id]) or nil end
M.nearby = function(pos, radius)
    local found = {}
    if time - snapshotTime > 5 then return found end
    for id, track in pairs(tracks) do
        if not hidden[id] then
            local p = pose(track)
            local d2 = (p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2
            if d2 < radius ^ 2 then found[#found + 1] = { id = id, pose = p, distance = d2 } end
        end
    end
    return found
end
return M
