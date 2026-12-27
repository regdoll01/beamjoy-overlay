-- SPDX-License-Identifier: GPL-3.0-only
local M = { dependencies = { "beamjoy_vehicles" } }
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local MODEL, CONFIG, PLATE = "simple_traffic", "/vehicles/simple_traffic/vivace_base.pc", "BJGPOOL"
local PARK_DEPTH, PROMOTE_DIST, DEMOTE_DIST = 500, 95, 135
local PROMOTE_DELAY, PROMOTE_INTERVAL, GHOST_COOLDOWN = 0.12, 1, 4
local DEMOTE_COOLDOWN, CAP_INTERVAL = 4.5, 0.12
local generation, pending
local quota, time, nextSpawn, nextScan, nextCap = 0, 0, 0, 0, 0
local freeSlots, nextPromote, frame = 0, 0, 0
local owned, active, parkedServerVIDs, requested = {}, {}, {}, {}
local parkingVehicles = {}
local render

local function network()
    return extensions.MPVehicleGE
end

local function isVehicleActive(veh)
    if not veh then return false end
    if type(veh.getActive) == "function" then
        local state = veh:getActive()
        return state == true or state == 1
    end
    if be and type(be.getObjectActive) == "function" then
        local id = veh.getID and veh:getID()
        if id then
            local state = be:getObjectActive(id)
            return state == true or state == 1
        end
    end
    return false
end

local function isAiVehicle(id, serverVID)
    if (serverVID and (owned[serverVID] or active[serverVID])) or parkedServerVIDs[serverVID] then
        return true
    end
    if pending and pending.id == id then return true end
    for _, entry in pairs(owned) do
        if entry.id == id then return true end
    end
    local bjVehicles = beamjoy_vehicles and beamjoy_vehicles.vehicles
    local bjRecord = bjVehicles and bjVehicles[id]
    return bjRecord ~= nil and bjRecord.isAi == true
end

local function collectVehicles(withMotion, excludeId)
    local vehicles = {}
    local mp = network()
    for i = 0, be:getObjectCount() - 1 do
        local veh = be:getObject(i)
        if isVehicleActive(veh) then
            local id = veh:getID()
            if id ~= excludeId and not parkingVehicles[id] and not (pending and not pending.serverVID and pending.id == id) then
                local p = veh:getPosition()
                if p and p.z > -200 and math.abs(p.x) <= 1000000 and math.abs(p.y) <= 1000000 then
                    local record = mp and mp.getVehicleByGameID(id)
                    local serverVID = record and record.serverVehicleString
                    if not parkedServerVIDs[serverVID] then
                        local obstacle = { vehId = id, x = p.x, y = p.y }
                        if withMotion then
                            local dir = veh:getDirectionVector()
                            local length = dir and math.sqrt(dir.x * dir.x + dir.y * dir.y) or 0
                            if length > 0 then obstacle.hx, obstacle.hy = dir.x / length, dir.y / length end
                            local vel = veh:getVelocity()
                            if vel then
                                obstacle.speed = vel:length()
                                if type(vel.x) == "number" and type(vel.y) == "number" then
                                    obstacle.vx, obstacle.vy = vel.x, vel.y
                                end
                            else
                                obstacle.speed = 0
                            end
                            if record and not isAiVehicle(id, serverVID) then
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
    if entry and (not entry.parked or (veh and (parkedServerVIDs[serverVID] ~= veh or isVehicleActive(veh)))) then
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
    quota, time, nextSpawn, nextScan, nextCap = 0, 0, 0, 0, 0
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

local function restHeight(entry, veh)
    if entry and entry.hOff and entry.hOff > 0.01 and entry.hOff <= 1.2 then
        return entry.hOff
    end
    if veh and veh.initialNodePosBB and type(veh.getInitialNodePosition) == "function"
        and type(veh.getRefNodeId) == "function" then
        local ok, ref = pcall(veh.getInitialNodePosition, veh, veh:getRefNodeId())
        local minExt = veh.initialNodePosBB.minExtents
        if ok and ref and minExt and type(ref.z) == "number" and type(minExt.z) == "number" then
            local h = ref.z - minExt.z
            if h == h and h >= 0 and h <= 1.2 then
                if entry and h > 0.01 then entry.hOff = h end
                return h
            end
        end
    end
    return 0
end

local function placeOnRoad(veh, p, z, hx, hy, entry)
    local q = quatFromDir(vec3(-hx, -hy, 0), vec3(0, 0, 1))
    local h = restHeight(entry, veh)
    resetPhysics(veh)
    veh:setPositionRotation(p.x, p.y, z + h, q.x, q.y, q.z, q.w)
end

local function wakeObserver(state, veh)
    local p, z, hx, hy = promotionPose(state.pose)
    if not p then return false end
    local current = veh:getPosition()
    local needsPlacement = state.wasParked or not isVehicleActive(veh)
        or (current and current.z == current.z and current.z < z - PARK_DEPTH / 2)
    veh:setActive(1)
    if needsPlacement then
        -- BeamNG only applies the reset and transform while physics is active.
        placeOnRoad(veh, p, z, hx, hy)
    end
    state.wasParked = nil
    return true
end

local function updateShell(state, entry, veh)
    if not (render and render.setShell and state.ghostId and veh) then return end
    local p = veh:getPosition()
    if not p then return end
    local dir = veh:getDirectionVector()
    local hx, hy = state.launch and state.launch.hx or 0, state.launch and state.launch.hy or 1
    local len = dir and math.sqrt(dir.x * dir.x + dir.y * dir.y) or 0
    if len > 0.1 then hx, hy = dir.x / len, dir.y / len end
    local h = restHeight(entry, veh)
    render.setShell(state.ghostId, p.x, p.y, p.z - h, hx, hy)
end

local function promoteOwner(state, entry, veh)
    local p, z, hx, hy = promotionPose(state.pose)
    if not p then return end
    veh:setActive(1)
    veh:setMeshAlpha(0, "")
    placeOnRoad(veh, p, z, hx, hy, entry)
    entry.parked = false
    state.shown = false
    state.launch = { at = time + PROMOTE_DELAY, hx = hx, hy = hy, speed = p.speed, roadZ = z }
    if render and render.setShell then
        render.setShell(state.ghostId, p.x, p.y, z, hx, hy)
    end
end

local function finishPromotion(state, entry, veh)
    local launch = state.launch
    local speed = launch.speed or 0
    local p = veh:getPosition()
    if p and launch.roadZ and not entry.hOff then
        local settledH = p.z - launch.roadZ
        if settledH == settledH and settledH > 0.01 and settledH <= 1.2 then
            entry.hOff = settledH
        end
    end
    if speed == speed and math.abs(speed) < math.huge then
        speed = math.max(0, math.min(speed, 25))
        local hx, hy = launch.hx, launch.hy
        local factor = 1
        local function dampFor(ox, oy)
            local dx, dy = ox - p.x, oy - p.y
            local ahead = dx * hx + dy * hy
            if ahead > 0 and ahead < 32 and math.abs(dx * hy - dy * hx) < 3.2 then
                factor = math.min(factor, math.max(0, (ahead - 16) / 16))
            end
        end
        for _, other in ipairs(collectVehicles(false, veh:getID())) do
            dampFor(other.x, other.y)
        end
        if render and render.nearby then
            for _, ghost in ipairs(render.nearby(p, 34)) do
                if ghost.id ~= state.ghostId then
                    dampFor(ghost.pose.x, ghost.pose.y)
                end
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
    render.hideGhost(state.ghostId)
    state.shown, state.hidden, entry.driving = true, true, id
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

local function recoverVisual(state, entry)
    if state.ghostId and render then
        if render.setShell then render.setShell(state.ghostId, nil) end
        if state.hidden then
            render.showGhost(state.ghostId)
            state.hidden = nil
        end
    end
    if state.launch then
        local localVeh = entry and be:getObjectByID(entry.id)
        if localVeh then localVeh:setMeshAlpha(1, "") end
        state.launch, state.shown = nil, nil
    end
    state.vehicle, state.cap, state.capT = nil, nil, nil
end

local function updateReal()
    for serverVID, state in pairs(active) do
        local veh, entry = vehicle(serverVID), owned[serverVID]
        if veh and not parkingVehicles[veh:getID()] then
            if state.vehicle ~= veh and (entry or wakeObserver(state, veh)) then
                state.vehicle, state.launch, state.shown, state.cap, state.capT = veh, nil, nil, nil, nil
            end
            if entry and not state.launch then
                promoteOwner(state, entry, veh)
            elseif entry and not state.shown and time >= state.launch.at and validPosition(veh) then
                finishPromotion(state, entry, veh)
            elseif entry and state.launch and not state.shown and validPosition(veh) then
                updateShell(state, entry, veh)
            end
            if state.vehicle == veh and not state.hidden and (not entry or state.shown) and validPosition(veh) then
                render.hideGhost(state.ghostId)
                state.hidden = true
            end
        else
            recoverVisual(state, entry)
        end
    end
    for serverVID in pairs(parkedServerVIDs) do hideParked(serverVID) end
end

local function round(value)
    return math.floor(value + 0.5)
end

local function capReal(veh, state, p, direction, vehicles)
    if not isVehicleActive(veh) then return end
    local length = direction and math.sqrt(direction.x * direction.x + direction.y * direction.y) or 0
    if not p or length < 0.1 then return end
    local hx, hy = direction.x / length, direction.y / length
    local vel = veh:getVelocity()
    local sp = vel and vel:length() or 0
    local reach = math.max(32, math.min(50, 15 + sp * 2.5 + sp * sp / 6))
    local ownId = veh:getID()
    local lAlong, lV, lReal, touch

    local function consider(ox, oy, ovx, ovy, ospeed, ohx, ohy, isReal)
        local dx, dy = ox - p.x, oy - p.y
        local along = dx * hx + dy * hy
        if along <= 0.5 or along >= reach then return end
        local lateral = math.abs(dx * hy - dy * hx)
        local dot = ohx and ohy and (hx * ohx + hy * ohy) or nil
        -- Ghosts yield to real cars in ghostTrafficSim; avoid capping a real AI car for a
        -- stopped/yielding crossing or oncoming ghost so the two never deadlock at an intersection.
        if not isReal and dot and dot < 0.45 then
            if dot <= -0.35 or (ospeed or 0) < 1.5 or lateral >= 2.2 or along >= 10 then
                return
            end
        end
        local latLimit = 2.6
        if ohx and ohy then
            local cross = math.abs(hx * ohy - hy * ohx)
            latLimit = math.min(3.8, 2.3 * cross + 1.0 * math.abs(dot) + 1.2)
        end
        local ov = 0
        if ovx and ovy then
            ov = math.max(0, ovx * hx + ovy * hy)
        elseif ospeed and dot then
            ov = math.max(0, ospeed * dot)
        end
        if lateral < latLimit and (isReal or not dot or dot > 0.3 or ov < 1.5) then
            if not lAlong or along < lAlong then
                lAlong, lV, lReal = along, ov, isReal
            end
        end
        if not touch and sp > 0.3 then
            local T = 0.6
            local px, py = p.x + hx * sp * T, p.y + hy * sp * T
            local gx = ox + (ovx or (ohx and ospeed and ohx * ospeed) or 0) * T
            local gy = oy + (ovy or (ohy and ospeed and ohy * ospeed) or 0) * T
            local tdx, tdy = gx - px, gy - py
            local tAlong = tdx * hx + tdy * hy
            local tAcross = math.abs(tdx * hy - tdy * hx)
            if tAlong > 0 and tAlong < 5.5 and tAcross < 2.2 then
                touch = true
            end
        end
        if not touch and along < 7.5 and lateral < 2.4 then
            touch = true
        end
    end

    if render and render.nearby then
        for _, ghost in ipairs(render.nearby(p, reach)) do
            if ghost.id ~= state.ghostId then
                local angle = math.rad(ghost.pose.yaw or 0)
                consider(ghost.pose.x, ghost.pose.y, nil, nil, ghost.pose.speed or 0, math.sin(angle), math.cos(angle), false)
            end
        end
    end
    for _, other in ipairs(vehicles or {}) do
        if other.vehId ~= ownId then
            consider(other.x, other.y, other.vx, other.vy, other.speed or 0, other.hx, other.hy, true)
        end
    end

    local speed
    if touch then
        speed = 0
    elseif lAlong then
        local gap = math.max(0, lAlong - 4.8)
        local want = lReal and (4 + 1.3 * sp) or (2 + 0.8 * sp)
        local cap = math.min(math.sqrt(lV * lV + 5 * math.max(0, gap - 3)), lV + (gap - want) * 0.8)
        if cap < 0.25 then cap = 0 end
        speed = math.floor(cap * 4 + 0.5) / 4
    end

    if speed == nil then
        if state.cap ~= nil and time - (state.capT or 0) > 0.6 then
            state.cap = nil
            veh:queueLuaCommand('ai.setSpeedMode("legal")')
        end
    else
        state.capT = time
        if state.cap == nil or (speed == 0) ~= (state.cap == 0) or math.abs(speed - state.cap) > 0.25 then
            state.cap = speed
            veh:queueLuaCommand(string.format('ai.setSpeedMode("limit"); ai.setSpeed(%.2f)', speed))
        end
    end
end

local function updateCaps()
    local targets
    for serverVID, state in pairs(active) do
        if owned[serverVID] and state.shown and state.vehicle and isVehicleActive(state.vehicle) then
            targets = targets or {}
            targets[#targets + 1] = state
        end
    end
    if not targets then return end
    local vehicles = collectVehicles(true)
    for _, state in ipairs(targets) do
        local veh = state.vehicle
        capReal(veh, state, veh:getPosition(), veh:getDirectionVector(), vehicles)
    end
end

local function clearForPromotion(pose, vehicles)
    local angle = math.rad(pose.yaw or 0)
    local hx, hy = math.sin(angle), math.cos(angle)
    for _, other in ipairs(vehicles) do
        local dx, dy = other.x - pose.x, other.y - pose.y
        if dx * dx + dy * dy < 16 ^ 2 then return false end
        local ahead = dx * hx + dy * hy
        local lateral = math.abs(dx * hy - dy * hx)
        if ahead > 0 and ahead < 28 and lateral < 3.2 and (other.speed or 0) < 1.5 then
            return false
        end
    end
    return true
end

local function scan(pos)
    for id, untilTime in pairs(requested) do
        if untilTime <= time then requested[id] = nil end
    end
    if freeSlots > 0 and time >= nextPromote then
        local vehicles = collectVehicles(true)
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
    if roadReady and pos and time >= nextCap then
        nextCap = time + CAP_INTERVAL
        updateCaps()
    end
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
