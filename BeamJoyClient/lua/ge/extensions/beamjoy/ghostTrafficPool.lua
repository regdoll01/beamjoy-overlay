-- SPDX-License-Identifier: GPL-3.0-only
local M = { dependencies = { "beamjoy_vehicles" } }
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local MODEL, CONFIG, PLATE = "simple_traffic", "/vehicles/simple_traffic/vivace_base.pc", "BJGPOOL"
local PARK_DEPTH, PROMOTE_DIST, DEMOTE_DIST = 500, 95, 135
local PROMOTE_DELAY, PROMOTE_INTERVAL, GHOST_COOLDOWN = 0.12, 1, 4
local DEMOTE_COOLDOWN = 4.0
local generation, pending
local quota, time, nextSpawn, nextScan = 0, 0, 0, 0
local freeSlots, nextPromote, frame = 0, 0, 0
local owned, active, parkedServerVIDs, requested = {}, {}, {}, {}
local parkingVehicles = {}
local render

local function network()
    return extensions.MPVehicleGE
end

local function collectVehicles(withMotion, excludeId)
    local vehicles = {}
    local mp = network()
    for i = 0, be:getObjectsCount() - 1 do
        local veh = be:getObject(i)
        if veh and (veh.active == 1 or veh.active == true) then
            local id = veh:getID()
            if id ~= excludeId and not parkingVehicles[id] and not (pending and not pending.serverVID and pending.id == id) then
                local p = veh:getPosition()
                if p and p.z > -200 and math.abs(p.x) <= 1000000 and math.abs(p.y) <= 1000000 then
                    local record = mp and mp.getVehicleByGameID(id)
                    local serverVID = record and record.serverVehicleString
                    if not parkedServerVIDs[serverVID] then
                        local obstacle = { x = p.x, y = p.y }
                        if withMotion then
                            local dir = veh:getDirectionVector()
                            local length = math.sqrt(dir.x * dir.x + dir.y * dir.y)
                            if length > 0 then obstacle.hx, obstacle.hy = dir.x / length, dir.y / length end
                            obstacle.speed = veh:getVelocity():length()
                            if record and not record.isAi and not active[serverVID] then
                                obstacle.playerId = tonumber(record.ownerID)
                            end
                        end
                        vehicles[#vehicles + 1] = obstacle
                    end
                end
            end
        end
    end
    return vehicles
end

local function vehicle(serverVID)
    local mp = network()
    local record = mp and mp.getVehicleByServerID(serverVID)
    if record and record.isSpawned ~= false and record.gameVehicleID and record.gameVehicleID > 0 then
        return be:getObjectByID(record.gameVehicleID)
    end
end

local function poseFromRow(row)
    return { x = row[2] / 10, y = row[3] / 10, yaw = row[4], speed = (row[5] or 0) / 10 }
end

local function surface(x, y, hx, hy, radius, profile)
    local edge, s, lane = roads.closest(x, y, hx, hy, radius)
    if not edge then return nil end
    local height = profile and roads.profile(edge, s, lane)
    if height and math.abs(height) <= 1000000 then return height end
    local _, _, z = roads.point(edge, s, lane)
    return z
end

local function resetPhysics(veh)
    if veh.requestReset and RESET_PHYSICS ~= nil then
        veh:requestReset(RESET_PHYSICS)
    else
        veh:queueLuaCommand("obj:requestReset(RESET_PHYSICS)")
    end
end

local function park(entry, veh)
    local id = veh:getID()
    if parkingVehicles[id] then return end
    if entry.driving then
        extensions.gameplay_traffic.removeTraffic(entry.driving)
        entry.driving = nil
    end
    veh.playerUsable, veh.uiState = false, 0
    veh:queueLuaCommand('ai.setMode("disabled")')
    resetPhysics(veh)
    local p = entry.parking
    veh:setPositionRotation(p.x, p.y, p.z, 0, 0, 0, 1)
    veh:setMeshAlpha(1, "")
    parkingVehicles[id] = { vehicle = veh, after = frame + 1 }
end

local function hideParked(serverVID)
    local veh = vehicle(serverVID)
    local entry = owned[serverVID]
    if entry and (not entry.parked or (veh and (parkedServerVIDs[serverVID] ~= veh or veh.active == 1))) then
        local localVehicle = veh or be:getObjectByID(entry.id)
        if localVehicle then park(entry, localVehicle) end
        entry.parked = true
    elseif not entry and veh and parkedServerVIDs[serverVID] ~= veh then
        veh:setActive(0)
    end
    -- Keep the flag for queued remote spawns and rematerialized objects.
    parkedServerVIDs[serverVID] = veh or true
end

local function onRealState(gen, state)
    if gen ~= generation then return end
    local serverVID, previous = state.serverVID, active[state.serverVID]
    if state.active then
        if previous and previous.lease == state.lease then return end
        state.wasParked = parkedServerVIDs[serverVID] ~= nil or (previous and previous.wasParked)
        parkedServerVIDs[serverVID] = nil
        active[serverVID] = state
    else
        if state.ghostId then
            render.showGhost(state.ghostId, state.pose and poseFromRow(state.pose))
            requested[state.ghostId] = time + 5
        end
        active[serverVID] = nil
        if owned[serverVID] then owned[serverVID].registered = true end
        hideParked(serverVID)
    end
end

local function clear()
    for serverVID, state in pairs(active) do
        render.showGhost(state.ghostId)
        local veh = vehicle(serverVID)
        if veh then veh:setActive(0) end
    end
    for _, entry in pairs(owned) do
        local veh = be:getObjectByID(entry.id)
        if veh then
            if entry.driving then park(entry, veh) end
            veh:delete()
        end
    end
    if pending and not pending.serverVID then
        local veh = be:getObjectByID(pending.id)
        if veh then veh:delete() end
    end
    generation, pending = nil, nil
    quota, time, nextSpawn, nextScan = 0, 0, 0, 0
    freeSlots, nextPromote, frame = 0, 0, 0
    owned, active, parkedServerVIDs, requested = {}, {}, {}, {}
    parkingVehicles = {}
end

local function spawnOne(pos)
    local config = jsonReadFile(CONFIG)
    if type(config) ~= "table" then return nil end
    config.licenseName = PLATE
    local p = vec3(pos.x, pos.y, pos.z - PARK_DEPTH)
    local ok, veh = pcall(spawn.spawnVehicle, MODEL, config, p, quat(0, 0, 0, 1), {
        licenseText = PLATE, autoEnterVehicle = false, cling = false,
        centeredPosition = false, removeWhenNoPositionFound = false,
    })
    if not ok or not veh then return nil end
    local id = veh:getID()
    beamjoy_vehicles.markVehicleAsAi(id)
    return { id = id, parking = p, untilTime = time + 20, registerAt = time }
end

local function updateInventory(pos, canSpawn)
    local count = 0
    for serverVID, entry in pairs(owned) do
        if be:getObjectByID(entry.id) then count = count + 1 else owned[serverVID] = nil end
    end
    for serverVID, entry in pairs(owned) do
        if count <= quota then break end
        if not active[serverVID] then
            local veh = be:getObjectByID(entry.id)
            if veh then veh:delete() end
            if pending == entry then pending = nil end
            owned[serverVID], count = nil, count - 1
        end
    end
    if pending then
        local veh = be:getObjectByID(pending.id)
        if pending.registered or not veh then
            pending = nil
        elseif count + (pending.serverVID and 0 or 1) > quota or time >= pending.untilTime then
            veh:delete()
            if pending.serverVID then owned[pending.serverVID] = nil end
            pending = nil
        else
            local record = network().getVehicleByGameID(pending.id)
            local serverVID = record and record.serverVehicleString
            local vid = serverVID and tonumber(serverVID:match("^%d+%-(%d+)$"))
            if vid and time >= pending.registerAt then
                if not pending.parked then
                    park(pending, veh)
                    pending.serverVID, pending.parked = serverVID, true
                    owned[serverVID] = pending
                    parkedServerVIDs[serverVID] = veh
                end
                if not parkingVehicles[pending.id] then
                    pending.registerAt = time + 1
                    beamjoy_communications.send("ghostTrafficPoolRegister", generation, vid)
                end
            end
        end
        return
    end
    if count < quota and pos and canSpawn and network() and time >= nextSpawn then
        nextSpawn = time + 1
        pending = spawnOne(pos)
        if not pending then
            nextSpawn = time + 5
            if log then log("W", "BeamJoy Ghost Traffic", "Could not spawn a stock pool vehicle") end
        end
    end
end

local function promotionPose(row)
    local p = poseFromRow(row)
    local angle = math.rad(p.yaw)
    local hx, hy = math.sin(angle), math.cos(angle)
    if not (math.abs(hx) <= 1 and math.abs(hy) <= 1 and math.abs(p.x) <= 1000000 and math.abs(p.y) <= 1000000) then return end
    local z = surface(p.x, p.y, hx, hy, 25, true)
    if not z or not (math.abs(z) <= 1000000) then return end
    return p, z, hx, hy
end

local function placeOnRoad(veh, p, z, hx, hy)
    local q = quatFromDir(vec3(-hx, -hy, 0), vec3(0, 0, 1))
    resetPhysics(veh)
    veh:setPositionRotation(p.x, p.y, z + 0.35, q.x, q.y, q.z, q.w)
end

local function wakeObserver(state, veh)
    local p, z, hx, hy = promotionPose(state.pose)
    if not p then return false end
    local current = veh:getPosition()
    local needsPlacement = state.wasParked or veh.active == 0 or veh.active == false
        or (current and current.z == current.z and current.z < z - PARK_DEPTH / 2)
    veh:setActive(1)
    if needsPlacement then
        -- BeamNG only applies the reset and transform while physics is active.
        placeOnRoad(veh, p, z, hx, hy)
    end
    state.wasParked = nil
    return true
end

local function promoteOwner(state, entry, veh)
    local p, z, hx, hy = promotionPose(state.pose)
    if not p then return end
    veh:setActive(1)
    veh:setMeshAlpha(0, "")
    placeOnRoad(veh, p, z, hx, hy)
    entry.parked = false
    state.shown = false
    state.launch = { at = time + PROMOTE_DELAY, hx = hx, hy = hy, speed = p.speed, roadZ = z }
end

local function finishPromotion(state, entry, veh)
    local launch = state.launch
    local speed = launch.speed or 0
    if speed == speed and math.abs(speed) < math.huge then
        speed = math.max(0, math.min(speed, 25))
        local p, hx, hy = veh:getPosition(), launch.hx, launch.hy
        local factor = 1
        for _, other in ipairs(collectVehicles(false, veh:getID())) do
            local dx, dy = other.x - p.x, other.y - p.y
            local ahead = dx * hx + dy * hy
            if ahead > 0 and ahead < 28 and math.abs(dx * hy - dy * hx) < 3 then
                factor = math.min(factor, math.max(0, (ahead - 14) / 14))
            end
        end
        speed = speed * factor
        veh:applyClusterVelocityScaleAdd(veh:getRefNodeId(), 0, launch.hx * speed, launch.hy * speed, 0)
    end
    -- Register the driver with the game engine without its separate vehicle pool or respawns.
    local id = veh:getID()
    local traffic = extensions.gameplay_traffic
    if entry.driving and entry.driving ~= id then traffic.removeTraffic(entry.driving) end
    map.request(id, -1)
    traffic.insertTraffic(id, false, true)
    local driver = traffic.getTrafficData()[id]
    if driver then driver.enableRespawn, driver.ignoreForceTeleport = false, true end
    veh.playerUsable, veh.uiState = false, 0
    veh:queueLuaCommand('ai.setMode("traffic")')
    veh:setMeshAlpha(1, "")
    state.shown, entry.driving = true, id
    beamjoy_communications.send("ghostTrafficPromoteAck", generation, state.ghostId, state.serverVID, state.lease, launch.roadZ)
end

local function validPosition(veh)
    local p = veh:getPosition()
    if not p or not (math.abs(p.x) <= 1000000 and math.abs(p.y) <= 1000000 and math.abs(p.z) <= 1000000)
        or (p.x == 0 and p.y == 0 and p.z == 0) then return false end
    -- A remote object can exist and still be at the nonzero underground parking position.
    local z = surface(p.x, p.y, 0, 0, 40, false)
    return z ~= nil and math.abs(p.z - z) < 50
end

local function updateReal()
    for serverVID, state in pairs(active) do
        local veh, entry = vehicle(serverVID), owned[serverVID]
        if veh and not parkingVehicles[veh:getID()] then
            if state.vehicle ~= veh and (entry or wakeObserver(state, veh)) then
                state.vehicle, state.launch, state.shown = veh, nil, nil
            end
            if entry and not state.launch then
                promoteOwner(state, entry, veh)
            elseif entry and not state.shown and time >= state.launch.at and validPosition(veh) then
                finishPromotion(state, entry, veh)
            end
            if state.vehicle == veh and not state.hidden and (not entry or state.shown) and validPosition(veh) then
                render.hideGhost(state.ghostId)
                state.hidden = true
            end
        else
            if state.hidden then render.showGhost(state.ghostId); state.hidden = nil end
            state.vehicle = nil
        end
    end
    for serverVID in pairs(parkedServerVIDs) do hideParked(serverVID) end
end

local function round(value)
    return math.floor(value + 0.5)
end

local function capReal(veh, state, p, direction)
    local speed
    for _, ghost in ipairs(render.nearby(p, 45)) do
        local dx, dy = ghost.pose.x - p.x, ghost.pose.y - p.y
        local gap = dx * direction.x + dy * direction.y
        local lateral = math.abs(dx * direction.y - dy * direction.x)
        if gap > 0 and lateral < 3 then
            local cap = math.max(0, ghost.pose.speed + (gap - 10) * 0.6)
            speed = math.min(speed or cap, cap)
        end
    end
    speed = speed and round(speed)
    if speed ~= state.cap then
        state.cap = speed
        veh:queueLuaCommand(speed and string.format('ai.setSpeedMode("limit"); ai.setSpeed(%d)', speed) or 'ai.setSpeedMode("off")')
    end
end

local function clearForPromotion(pose, vehicles)
    for _, other in ipairs(vehicles) do
        if (other.x - pose.x) ^ 2 + (other.y - pose.y) ^ 2 < 10 ^ 2 then return false end
    end
    return true
end

local function scan(pos)
    for id, untilTime in pairs(requested) do
        if untilTime <= time then requested[id] = nil end
    end
    if freeSlots > 0 and time >= nextPromote then
        local vehicles = collectVehicles(false)
        local nearest
        for _, ghost in ipairs(render.nearby(pos, PROMOTE_DIST)) do
            if not requested[ghost.id] and (not nearest or ghost.distance < nearest.distance)
                and clearForPromotion(ghost.pose, vehicles) then
                nearest = ghost
            end
        end
        if nearest then
            requested[nearest.id], nextPromote = time + GHOST_COOLDOWN, time + PROMOTE_INTERVAL
            beamjoy_communications.send("ghostTrafficPromote", generation, nearest.id)
        end
    end
    for serverVID, state in pairs(active) do
        if owned[serverVID] and state.shown and state.vehicle then
            local veh = state.vehicle
            local p, dir = veh:getPosition(), veh:getDirectionVector()
            capReal(veh, state, p, dir)
            if (p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2 > DEMOTE_DIST ^ 2 and time >= (state.demoteAt or 0) then
                state.demoteAt = time + DEMOTE_COOLDOWN
                beamjoy_communications.send("ghostTrafficDemote", generation, state.ghostId,
                    round(p.x * 10), round(p.y * 10), round(math.deg(math.atan2(dir.x, dir.y))) % 360,
                    math.min(1000, round(veh:getVelocity():length() * 10)))
            end
        end
    end
end

function M.start(gen, renderer)
    generation, render = gen, renderer
end

function M.update(dt, pos, camera, roadReady, canSpawn)
    if not generation then return end
    time = time + dt
    frame = frame + 1
    updateReal()
    for id, parking in pairs(parkingVehicles) do
        if frame >= parking.after then
            if be:getObjectByID(id) == parking.vehicle then parking.vehicle:setActive(0) end
            parkingVehicles[id] = nil
        end
    end
    updateInventory(pos or camera, canSpawn)
    if roadReady and pos and time >= nextScan then
        nextScan = time + 0.35
        scan(pos)
    end
end

function M.handlers()
    return {
        ghostTrafficPoolQuota = function(gen, count) if gen == generation then quota = count end end,
        ghostTrafficPoolAvailability = function(gen, count) if gen == generation then freeSlots = count end end,
        ghostTrafficRealState = onRealState,
        ghostTrafficPoolRemove = function(gen, serverVID)
            if gen == generation then parkedServerVIDs[serverVID] = nil end
        end,
    }
end

M.clear = clear
M.collectVehicles = collectVehicles
M.ownsLocal = function(id)
    if pending and pending.id == id then return true end
    for _, entry in pairs(owned) do
        if entry.id == id then return true end
    end
    return false
end
return M
