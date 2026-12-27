-- SPDX-License-Identifier: GPL-3.0-only
local M = { dependencies = { "beamjoy_vehicles" } }
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local MODEL, CONFIG, PLATE = "simple_traffic", "/vehicles/simple_traffic/vivace_base.pc", "BJGPOOL"
local PARK_DEPTH, PROMOTE_DIST, DEMOTE_DIST = 500, 95, 135
local generation, pending
local quota, time, nextSpawn, nextScan = 0, 0, 0, 0
local owned, active, parkedServerVIDs, requested = {}, {}, {}, {}
local render

local function network()
    return extensions.MPVehicleGE
end

local function vehicle(serverVID)
    local mp = network()
    local record = mp and mp.getVehicleByServerID(serverVID)
    if record and record.isSpawned ~= false and record.gameVehicleID and record.gameVehicleID > 0 then
        return be:getObjectByID(record.gameVehicleID)
    end
end

local function poseFromRow(row)
    return { x = row[2] / 10, y = row[3] / 10, yaw = row[4], speed = row[5] / 10 }
end

local function surface(x, y, hx, hy, radius, profile)
    local edge, s, lane = roads.closest(x, y, hx, hy, radius)
    if not edge then return nil end
    if profile then return roads.profile(edge, s, lane) end
    local _, _, z = roads.point(edge, s, lane)
    return z
end

local function park(entry, veh)
    if entry.driving then
        extensions.gameplay_traffic.removeTraffic(entry.id)
        entry.driving = nil
    end
    veh.playerUsable, veh.uiState = false, 0
    veh:queueLuaCommand('ai.setMode("disabled")')
    veh:applyClusterVelocityScaleAdd(veh:getRefNodeId(), 0, 0, 0, 0)
    local p = entry.parking
    veh:setPositionRotation(p.x, p.y, p.z, 0, 0, 0, 1)
    veh:setMeshAlpha(1, "")
    veh:setActive(0)
end

local function hideParked(serverVID)
    local veh = vehicle(serverVID)
    local entry = owned[serverVID]
    if entry and (not entry.parked or (veh and veh.active == 1)) then
        local localVehicle = be:getObjectByID(entry.id)
        if localVehicle then park(entry, localVehicle) end
        entry.parked = true
    elseif veh and parkedServerVIDs[serverVID] ~= veh then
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
    owned, active, parkedServerVIDs, requested = {}, {}, {}, {}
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
                end
                pending.registerAt = time + 1
                beamjoy_communications.send("ghostTrafficPoolRegister", generation, vid)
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

local function promoteOwner(state, entry, veh)
    local p = poseFromRow(state.pose)
    local angle = math.rad(p.yaw)
    local hx, hy = math.sin(angle), math.cos(angle)
    local z = surface(p.x, p.y, hx, hy, 25, true)
    if not z then return end
    local q = quatFromDir(vec3(-hx, -hy, 0), vec3(0, 0, 1))
    veh:setActive(1)
    entry.parked = false
    veh:setPositionRotation(p.x, p.y, z + 0.3, q.x, q.y, q.z, q.w)
    veh:applyClusterVelocityScaleAdd(veh:getRefNodeId(), 0, hx * p.speed, hy * p.speed, 0)
    -- Register the driver with the game engine without its separate vehicle pool or respawns.
    local traffic = extensions.gameplay_traffic
    map.request(entry.id, -1)
    traffic.insertTraffic(entry.id, false, true)
    local driver = traffic.getTrafficData()[entry.id]
    if driver then driver.enableRespawn, driver.ignoreForceTeleport = false, true end
    veh.playerUsable, veh.uiState = false, 0
    veh:queueLuaCommand('ai.setMode("traffic")')
    veh:setMeshAlpha(0, "")
    state.shown = false
    entry.parked, state.showAt = false, time + 0.1
    entry.driving = true
    beamjoy_communications.send("ghostTrafficPromoteAck", generation, state.ghostId, state.serverVID, state.lease, z)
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
        if veh then
            if state.vehicle ~= veh then
                state.vehicle = veh
                if entry then
                    promoteOwner(state, entry, veh)
                else
                    veh:setActive(1)
                end
            elseif entry and not state.showAt then
                promoteOwner(state, entry, veh)
            end
            if entry and state.showAt and not state.shown and time >= state.showAt then
                veh:setMeshAlpha(1, "")
                state.shown = true
            end
            if not state.hidden and (not entry or state.shown) and validPosition(veh) then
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

local function scan(pos)
    for id, untilTime in pairs(requested) do
        if untilTime <= time then requested[id] = nil end
    end
    local nearest
    for _, ghost in ipairs(render.nearby(pos, PROMOTE_DIST)) do
        if not requested[ghost.id] and (not nearest or ghost.distance < nearest.distance) then nearest = ghost end
    end
    if nearest then
        requested[nearest.id] = time + 1.5
        beamjoy_communications.send("ghostTrafficPromote", generation, nearest.id)
    end
    for serverVID, state in pairs(active) do
        if owned[serverVID] and state.shown and state.vehicle then
            local veh = state.vehicle
            local p, dir = veh:getPosition(), veh:getDirectionVector()
            capReal(veh, state, p, dir)
            if (p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2 > DEMOTE_DIST ^ 2 and time >= (state.demoteAt or 0) then
                state.demoteAt = time + 1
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
    updateReal()
    updateInventory(pos or camera, canSpawn)
    if roadReady and pos and time >= nextScan then
        nextScan = time + 0.35
        scan(pos)
    end
end

function M.handlers()
    return {
        ghostTrafficPoolQuota = function(gen, count) if gen == generation then quota = count end end,
        ghostTrafficRealState = onRealState,
        ghostTrafficPoolRemove = function(gen, serverVID)
            if gen == generation then parkedServerVIDs[serverVID] = nil end
        end,
    }
end

M.clear = clear
M.ownsLocal = function(id)
    if pending and pending.id == id then return true end
    for _, entry in pairs(owned) do
        if entry.id == id then return true end
    end
    return false
end
return M
