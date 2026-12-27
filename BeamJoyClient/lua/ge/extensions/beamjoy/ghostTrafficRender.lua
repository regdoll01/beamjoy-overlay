-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local FRAME = 1 / 3
local VISIBLE, RAY_DISTANCE = 475, 160
local LIGHT_DISTANCE, MAX_LIGHTS = 65, 8
local tracks, objects, pool, hidden, shells = {}, {}, {}, {}, {}
local lights = {}
local time, snapshotTime = 0, 0
local transform, right, forward, up, position
local paints = { {0.72, 0.74, 0.76}, {0.28, 0.38, 0.55}, {0.64, 0.26, 0.20}, {0.30, 0.32, 0.33} }

local function mix(a, b, t)
    return a + (b - a) * t
end

local function pose(track)
    local elapsed = time - track.at
    local target = track.target
    local factor = math.min(1, elapsed / FRAME)
    local start = track.start
    local yaw = start.yaw + ((target.yaw - start.yaw + 180) % 360 - 180) * factor
    local angle = math.rad(yaw)
    local extra = math.min(0.6, math.max(0, elapsed - FRAME)) * target.speed
    return {
        x = mix(start.x, target.x, factor) + math.sin(angle) * extra,
        y = mix(start.y, target.y, factor) + math.cos(angle) * extra,
        yaw = yaw, speed = target.speed,
    }
end

local function release(id)
    local object = objects[id]
    if object then
        object:setHidden(true)
        table.insert(pool, object)
        objects[id] = nil
    end
end

local function receive(rows)
    local nextTracks = {}
    snapshotTime = time
    for _, row in ipairs(rows) do
        local id = row[1]
        local target = { x = row[2] / 10, y = row[3] / 10, yaw = row[4], speed = row[5] / 10 }
        local previous = tracks[id]
        nextTracks[id] = { target = target, start = previous and pose(previous) or target,
            at = time, z = previous and previous.z }
    end
    for id in pairs(tracks) do
        if not nextTracks[id] then release(id) end
    end
    tracks = nextTracks
end

local function acquire(id, shape)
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
    end
    objects[id] = object
    return object
end

local function place(object, x, y, z, hx, hy)
    if not transform then
        transform = MatrixF(true)
        right, forward, up, position = vec3(0, 0, 0), vec3(0, 0, 0), vec3(0, 0, 1), vec3(0, 0, 0)
    end
    right.x, right.y, forward.x, forward.y = hy, -hx, hx, hy
    position.x, position.y, position.z = x, y, z
    transform:setColumn(0, right)
    transform:setColumn(1, forward)
    transform:setColumn(2, up)
    transform:setColumn(3, position)
    object:setTransform(transform)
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
            light:setField("brightness", 0, "0.7")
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

local function update(dt, camera, shape)
    time = time + dt
    if not camera or not shape then return end
    local lightState = core_environment and core_environment.getLightState and core_environment.getLightState()
    local nearby = {}
    local rendered = {}
    local function drawCar(id, x, y, z, hx, hy, useProfile)
        rendered[id] = true
        local d2 = (x - camera.x) ^ 2 + (y - camera.y) ^ 2
        if hidden[id] or d2 > VISIBLE ^ 2 then
            release(id)
            return
        end
        if z == nil then
            local edge, s, lane = roads.closest(x, y, hx, hy, 12)
            if not edge then
                release(id)
                return
            end
            local _, _, edgeZ = roads.point(edge, s, lane)
            z = (useProfile and d2 <= RAY_DISTANCE ^ 2) and roads.profile(edge, s, lane) or edgeZ
            local track = tracks[id]
            if track then
                z = track.z and mix(track.z, z, math.min(1, dt * 12)) or z
                track.z = z
            end
        end
        local object = objects[id] or acquire(id, shape)
        place(object, x, y, z, hx, hy)
        object:setHidden(false)
        if lightState and lightState.isNight and d2 <= LIGHT_DISTANCE ^ 2 then
            nearby[#nearby + 1] = { x = x, y = y, z = z, hx = hx, hy = hy, d2 = d2 }
        end
    end
    for id, track in pairs(tracks) do
        local shell = shells[id]
        if shell and not hidden[id] then
            drawCar(id, shell.x, shell.y, shell.z, shell.hx, shell.hy, false)
        elseif hidden[id] or time - snapshotTime > 5 then
            release(id)
        else
            local p = pose(track)
            local angle = math.rad(p.yaw)
            drawCar(id, p.x, p.y, nil, math.sin(angle), math.cos(angle), true)
        end
    end
    for id, shell in pairs(shells) do
        if not rendered[id] and not hidden[id] then
            drawCar(id, shell.x, shell.y, shell.z, shell.hx, shell.hy, false)
        end
    end
    if #nearby > 0 or #lights > 0 then updateLights(nearby) end
end

local function reset()
    for _, object in pairs(objects) do object:delete() end
    for _, object in ipairs(pool) do object:delete() end
    for _, light in ipairs(lights) do light:delete() end
    tracks, objects, pool, hidden, shells = {}, {}, {}, {}, {}
    lights = {}
    time, snapshotTime = 0, 0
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
M.setShell = function(id, x, y, z, hx, hy)
    if x == nil then
        shells[id] = nil
        return
    end
    shells[id] = { x = x, y = y, z = z, hx = hx, hy = hy }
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
