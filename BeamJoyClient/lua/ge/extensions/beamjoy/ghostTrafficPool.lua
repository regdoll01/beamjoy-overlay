-- SPDX-License-Identifier: GPL-3.0-only
local M = { dependencies = { "beamjoy_vehicles", "beamjoy_traffic" } }
local roads = require("ge/extensions/beamjoy/ghostTrafficRoads")
local pickPaint = require("ge/extensions/beamjoy/ghostTrafficRender").pickPaint
local DEFAULT_CATALOG = { { model = "simple_traffic", config = "vivace_base" } }
local catalog, heights, configRetry, nextConfig = DEFAULT_CATALOG, {}, {}, 1
local CONFIG_RETRY = 15
local PARK_DEPTH = 500
local PROMOTE_DIST, DEMOTE_DIST = 95, 135
local PROMOTE_DELAY, PROMOTE_INTERVAL, GHOST_COOLDOWN = 0.12, 1, 4
local OBSERVER_HANDOFF_LIMIT = 0.25
local URGENT_PROMOTE_INTERVAL, URGENT_GHOST_COOLDOWN = 0.25, 1.5
local DEMOTE_COOLDOWN, CAP_INTERVAL = 4.5, 0.12
local PAINT_FINISH = { metallic = 0.4, roughness = 0.6, clearcoat = 1, clearcoatRoughness = 0.05 }
local QUIET_T, REV_AT = 1.2, { 0.1, 0.5, 1.2 }
local WORN_DAMAGE = 30
local LEARN_K, LEARN_MIN_H, LEARN_MAX_H, LEARN_INTERVAL = 0.04, -0.35, 0.65, 0.25
local LEARN_MIN_SPEED, LEARN_MAX_DV, LEARN_STEADY_TIME = 3, 2.0, 1.0
local WORN_CMD = ' if beamstate and (beamstate.damage or 0) > %d then obj:queueGameEngineLua("if beamjoy_ghostTrafficPool and beamjoy_ghostTrafficPool.onRealWorn then beamjoy_ghostTrafficPool.onRealWorn(" .. obj:getId() .. ") end") end'
local QUIET_CMD = ' if particlefilter and particlefilter.nodeCollision and os.clockhp then if not particlefilter.gtEmit then particlefilter.gtEmit = particlefilter.nodeCollision particlefilter.nodeCollision = function(p) if os.clockhp() >= (particlefilter.gtQuiet or 0) then particlefilter.gtEmit(p) end end end particlefilter.gtQuiet = os.clockhp() + %.2f end'
local QUIET_RESTORE_CMD = ' if particlefilter and particlefilter.gtEmit then particlefilter.nodeCollision = particlefilter.gtEmit particlefilter.gtEmit = nil particlefilter.gtQuiet = nil end'
local SPIN_CMD = ' do local V = %.2f local L = obj:getDirectionVectorUp():cross(obj:getDirectionVector()) if wheels and wheels.wheels and v and v.data and v.data.nodes and physicsDt and physicsDt > 0 then local cen = {} for i, wd in pairs(wheels.wheels) do if wd.node1 and wd.node2 and wd.radius and wd.radius > 0 then cen[i] = (obj:getNodePosition(wd.node1) + obj:getNodePosition(wd.node2)) * 0.5 end end for _, n in pairs(v.data.nodes) do local wd = n.wheelID and wheels.wheels[n.wheelID] if wd and cen[n.wheelID] and n.nodeWeight then obj:applyForceVector(n.cid, L:cross(obj:getNodePosition(n.cid) - cen[n.wheelID]) * (V / wd.radius * n.nodeWeight / physicsDt)) end end end end'
local REV_CMD = 'do local e, g = powertrain and powertrain.getDevice and powertrain.getDevice("mainEngine"), powertrain and powertrain.getDevice and powertrain.getDevice("gearbox") if e and g and e.outputAV1 and e.maxAV and e.idleAV and type(g.outputAV1) == "number" and g.gearRatios and (g.gearIndex or 0) >= 1 then local out, best = math.abs(g.outputAV1), nil for i = g.maxGearIndex or #g.gearRatios, 1, -1 do local r = g.gearRatios[i] if r and r > 0 and out * r >= e.idleAV * 1.7 then best = i break end end if best and best > g.gearIndex and g.setGearIndex then g:setGearIndex(best) end local w = math.min(out * math.abs(g.gearRatios[g.gearIndex] or 0), e.maxAV * 0.8) if w > e.outputAV1 then e.outputAV1 = w end end end'
local HOLD_OFF_CMD = ' for k, m in pairs(package.loaded) do if type(k) == "string" and k:find("shiftLogic", 1, true) and type(m) == "table" and type(m.gearboxHandling) == "table" and m.gearboxHandling.arcadeAutoBrakeAVThreshold then local h = m.gearboxHandling if rawget(_G, "__bjGtHoldV") == nil then rawset(_G, "__bjGtHoldV", h.arcadeAutoBrakeAVThreshold) end h.arcadeAutoBrakeAVThreshold = 0 end end'
local HOLD_ON_CMD = ' local holdV = rawget(_G, "__bjGtHoldV") if holdV ~= nil then for k, m in pairs(package.loaded) do if type(k) == "string" and k:find("shiftLogic", 1, true) and type(m) == "table" and type(m.gearboxHandling) == "table" then m.gearboxHandling.arcadeAutoBrakeAVThreshold = holdV end end rawset(_G, "__bjGtHoldV", nil) end'
local generation, pending, spawnRequest
local spawnRequestSeq = 0
local spawnQuota, time, nextSpawn, nextScan, nextCap = 0, 0, 0, 0, 0
local spawnBackoff = 0
-- Server availability is capped by the active limit even when more cars are parked.
local availablePromotions, nextPromote, nextUrgentPromote, frame = 0, 0, 0, 0
local owned, active, parkedServerVIDs, requested = {}, {}, {}, {}
local parkingVehicles, pendingRev = {}, {}
local releasedVehicles, releasedServerVIDs, wakeServerVIDs = {}, {}, {}
local lastSlotSeq, lastLease, forgottenSlotSeq = {}, {}, {}
local render

local function network()
    return extensions and extensions.MPVehicleGE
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

local function isOwnPlayerRecord(record, id)
    return record and record.isLocal == true and not record.isAi and not isAiVehicle(id, record.serverVehicleString)
end

local function getCurrentOwnVehicle(mp)
    local veh = be and type(be.getPlayerVehicle) == "function" and be:getPlayerVehicle(0)
    if not veh then return nil end
    if not mp then return veh end
    local id = veh:getID()
    if isOwnPlayerRecord(mp.getVehicleByGameID(id), id) then return veh end
end

local function getOwnPlayerVehicle()
    local mp = network()
    local veh = getCurrentOwnVehicle(mp)
    if veh or not mp then return veh end
    for _, record in pairs(mp.getVehicles()) do
        local id = record.gameVehicleID
        if id and id > 0 and isOwnPlayerRecord(record, id) then
            veh = be:getObjectByID(id)
            if veh then return veh end
        end
    end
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

local function mpRecord(serverVID)
    local mp = network()
    return mp and mp.getVehicleByServerID(serverVID)
end

local function vehicle(serverVID)
    local record = mpRecord(serverVID)
    if record and record.isSpawned ~= false and record.gameVehicleID and record.gameVehicleID > 0 then
        return be:getObjectByID(record.gameVehicleID)
    end
end

local function poseFromRow(row)
    return { x = row[2] / 10, y = row[3] / 10, yaw = row[4], speed = (row[5] or 0) / 10, cfgIdx = row[6] }
end

local function surface(x, y, hx, hy, radius, profile)
    local edge, s, lane = roads.closest(x, y, hx, hy, math.min(radius, 12))
    if not edge and radius > 12 then edge, s, lane = roads.closest(x, y, hx, hy, radius) end
    if not edge then return nil end
    local slope = edge.dz or (edge.length > 0 and (edge.b.z - edge.a.z) / edge.length or 0)
    if not (math.abs(slope) < math.huge) then slope = 0 end
    slope = math.max(-0.25, math.min(0.25, slope))
    local height = profile and roads.profile(edge, s, lane)
    if height and math.abs(height) <= 1000000 then return height, slope end
    local _, _, z = roads.point(edge, s, lane)
    return z, slope
end

local function quietCmd()
    return QUIET_T > 0 and string.format(QUIET_CMD, QUIET_T) or ""
end

local function spinCmd(speed)
    return speed > 1 and string.format(SPIN_CMD, speed) or ""
end

local function holdCmd(speed)
    return speed > 3 and HOLD_OFF_CMD or ""
end

local function cancelPendingRev(id, serverVID)
    for i = #pendingRev, 1, -1 do
        local p = pendingRev[i]
        if (id and p.id == id) or (serverVID and p.serverVID == serverVID) then
            table.remove(pendingRev, i)
        end
    end
end

local function revLater(serverVID, id, speed)
    cancelPendingRev(id, serverVID)
    if speed > 3 then
        for i, delay in ipairs(REV_AT) do
            pendingRev[#pendingRev + 1] = {
                id = id,
                serverVID = serverVID,
                at = time + delay,
                last = i == #REV_AT,
            }
        end
    elseif QUIET_T > 0 then
        pendingRev[#pendingRev + 1] = {
            id = id,
            serverVID = serverVID,
            at = time + QUIET_T,
            quietOnly = true,
        }
    end
end

local function restoreVehicleState(entry, veh)
    if not (entry and veh) then return end
    if entry.holdOff then
        veh:queueLuaCommand(HOLD_ON_CMD)
    end
    if entry.quieted then
        veh:queueLuaCommand(QUIET_RESTORE_CMD)
    end
    entry.holdOff, entry.quieted = nil, nil
end

local function updatePendingRev()
    for i = #pendingRev, 1, -1 do
        local p = pendingRev[i]
        if time >= p.at then
            local entry = p.serverVID and owned[p.serverVID]
            local st = p.serverVID and active[p.serverVID]
            local veh = be:getObjectByID(p.id)
            local isActive = entry and st and st.shown and veh and isVehicleActive(veh) and not parkingVehicles[p.id]
            if p.quietOnly then
                if veh then
                    veh:queueLuaCommand(QUIET_RESTORE_CMD)
                    if entry then entry.quieted = nil end
                end
            elseif isActive then
                veh:queueLuaCommand(REV_CMD)
                if p.last then
                    restoreVehicleState(entry, veh)
                end
            elseif p.last and veh and entry and (entry.holdOff or entry.quieted) then
                restoreVehicleState(entry, veh)
            end
            table.remove(pendingRev, i)
        end
    end
end

local function paintCar(entry, veh, ghostId)
    if not (veh and type(ghostId) == "number") then return end
    local rgb, idx = pickPaint(ghostId)
    if entry and entry.paintIdx == idx and entry.paintedVeh == veh then return end
    local ok = true
    if ColorF then
        local cOk, color = pcall(function()
            return ColorF(rgb[1], rgb[2], rgb[3], 1):asLinear4F()
        end)
        if cOk and color then
            veh.color = color
            veh.colorPalette0 = color
            veh.colorPalette1 = color
        else
            ok = false
        end
    end
    local paint
    if type(createVehiclePaint) == "function" then
        local pOk, created = pcall(createVehiclePaint,
            { x = rgb[1], y = rgb[2], z = rgb[3], w = 1 },
            { PAINT_FINISH.metallic, PAINT_FINISH.roughness, PAINT_FINISH.clearcoat, PAINT_FINISH.clearcoatRoughness }
        )
        if pOk and created then paint = created end
    end
    if not paint then
        paint = {
            baseColor = { rgb[1], rgb[2], rgb[3], 1 },
            metallic = PAINT_FINISH.metallic,
            roughness = PAINT_FINISH.roughness,
            clearcoat = PAINT_FINISH.clearcoat,
            clearcoatRoughness = PAINT_FINISH.clearcoatRoughness,
        }
    end
    if type(veh.setMetallicPaintData) == "function" then
        local mOk = pcall(veh.setMetallicPaintData, veh, { paint, paint, paint })
        if not mOk then ok = false end
    end
    if entry and ok then
        entry.paintIdx, entry.paintedVeh = idx, veh
    end
    return ok
end

local observerPainted = setmetatable({}, { __mode = "k" })

local function isWorn(entry, veh)
    if entry and entry.worn then return true end
    local id = (veh and veh.getID and veh:getID()) or (entry and entry.id)
    if not id then return false end
    local mo = map and map.objects and map.objects[id]
    if mo and (tonumber(mo.damage) or 0) > WORN_DAMAGE then return true end
    local bj = beamjoy_vehicles and beamjoy_vehicles.vehicles and beamjoy_vehicles.vehicles[id]
    if bj and (tonumber(bj.damages) or 0) > WORN_DAMAGE then return true end
    return false
end

local function onRealWorn(id)
    if type(id) ~= "number" then return end
    for _, entry in pairs(owned) do
        if entry.id == id then
            entry.worn = true
            return
        end
    end
end

local function resetPhysics(veh)
    if veh.requestReset and RESET_PHYSICS ~= nil then
        veh:requestReset(RESET_PHYSICS)
    else
        veh:queueLuaCommand("obj:requestReset(RESET_PHYSICS)")
    end
end

local function repairVehicle(entry, veh)
    if not veh then return end
    if type(veh.resetBrokenFlexMesh) == "function" then
        pcall(veh.resetBrokenFlexMesh, veh)
    end
    if type(veh.requestReset) == "function" and RESET_ALL ~= nil then
        local ok = pcall(veh.requestReset, veh, RESET_ALL)
        if not ok then
            resetPhysics(veh)
        end
    elseif type(veh.reset) == "function" then
        local ok = pcall(veh.reset, veh)
        if not ok then
            resetPhysics(veh)
        end
    else
        veh:queueLuaCommand("obj:requestReset(RESET_ALL ~= nil and RESET_ALL or RESET_PHYSICS)")
    end
    if entry then
        entry.worn = nil
        entry.paintIdx, entry.paintedVeh = nil, nil
    end
end

local function park(entry, veh)
    local id = veh:getID()
    if parkingVehicles[id] then return end
    cancelPendingRev(id, entry and entry.serverVID)
    if entry.driving then
        extensions.gameplay_traffic.removeTraffic(entry.driving)
        entry.driving = nil
    end
    veh.playerUsable, veh.uiState = false, 0
    restoreVehicleState(entry, veh)
    if isWorn(entry, veh) then
        repairVehicle(entry, veh)
    else
        resetPhysics(veh)
    end
    veh:queueLuaCommand('ai.setMode("disabled")')
    local p = entry.parking
    veh:setPositionRotation(p.x, p.y, p.z, 0, 0, 0, 1)
    veh:setMeshAlpha(1, "")
    parkingVehicles[id] = { vehicle = veh, after = frame + 1 }
end

local function isReleasedServerVID(serverVID, veh, incomingSlotSeq)
    local fSeq = forgottenSlotSeq[serverVID]
    if incomingSlotSeq ~= nil and fSeq ~= nil then
        if incomingSlotSeq > fSeq then
            -- Guaranteed to be a brand-new server slot reusing this serverVID.
            releasedServerVIDs[serverVID] = nil
            wakeServerVIDs[serverVID] = nil
            return false
        end
        -- Guaranteed to be a stale packet from the forgotten slot.
        return true
    end
    local rel = releasedServerVIDs[serverVID]
    if not rel then return false end
    local record = mpRecord(serverVID)
    local recordId = record and record.gameVehicleID and record.gameVehicleID > 0 and record.gameVehicleID or nil
    if rel.id ~= nil and recordId and recordId ~= rel.id then
        releasedServerVIDs[serverVID] = nil
        wakeServerVIDs[serverVID] = nil
        return false
    end
    local target = veh or vehicle(serverVID)
    if not target then
        -- Do not clear releasedServerVIDs merely because record and target are temporarily nil.
        return true
    end
    local id = target.getID and target:getID()
    if rel.veh and target ~= rel.veh then
        releasedServerVIDs[serverVID] = nil
        wakeServerVIDs[serverVID] = nil
        return false
    end
    if rel.id ~= nil and id ~= nil and id ~= rel.id then
        releasedServerVIDs[serverVID] = nil
        wakeServerVIDs[serverVID] = nil
        return false
    end
    return true
end

local function markRemoteAi(veh)
    local id = veh:getID()
    local record = beamjoy_vehicles.vehicles[id]
    if record then
        record.isAi = true
    else
        beamjoy_vehicles.markVehicleAsAi(id)
    end
    veh.playerUsable, veh.uiState = false, 0
end

local function hideParked(serverVID, incomingSlotSeq)
    if isReleasedServerVID(serverVID, nil, incomingSlotSeq) then return end
    local veh = vehicle(serverVID)
    local entry = owned[serverVID]
    if entry and (not entry.parked or (veh and (parkedServerVIDs[serverVID] ~= veh or isVehicleActive(veh)))) then
        local localVehicle = veh or be:getObjectByID(entry.id)
        if localVehicle then park(entry, localVehicle) end
        entry.parked = true
    elseif not entry and veh and parkedServerVIDs[serverVID] ~= veh then
        markRemoteAi(veh)
        veh:setActive(0)
    end
    -- Keep the flag for queued remote spawns and rematerialized objects.
    parkedServerVIDs[serverVID] = veh or true
end

local function deferPromotion(id, cooldown)
    requested[id] = { normal = time + cooldown, urgent = time + URGENT_GHOST_COOLDOWN }
end

local function restoreMesh(state)
    local veh = state.meshHidden
    if veh and be:getObjectByID(state.meshHiddenId) == veh then veh:setMeshAlpha(1, "") end
    state.meshHidden, state.meshHiddenId = nil, nil
end

local function clearVisual(state)
    restoreMesh(state)
    if not state.ghostId then return end
    if state.hidden then
        render.showGhost(state.ghostId)
    elseif state.handoff and render.setShell then
        render.setShell(state.ghostId, nil)
    end
    state.hidden = nil
end

local function onRealState(gen, state)
    if gen ~= generation then return end
    local serverVID, previous = state.serverVID, active[state.serverVID]
    if isReleasedServerVID(serverVID, nil, state.slotSeq) then return end
    local slotSeq, lease = state.slotSeq, state.lease
    local prevSeq, prevLease = lastSlotSeq[serverVID], lastLease[serverVID]
    if slotSeq ~= nil and prevSeq ~= nil and slotSeq < prevSeq then return end
    local newSlot = slotSeq ~= nil and (prevSeq == nil or slotSeq > prevSeq)
    if (not newSlot or prevSeq == nil) and lease ~= nil and prevLease ~= nil and lease < prevLease then return end
    if newSlot then
        lastSlotSeq[serverVID], lastLease[serverVID] = slotSeq, lease
    elseif lease ~= nil then
        lastLease[serverVID] = math.max(prevLease or lease, lease)
    end
    wakeServerVIDs[serverVID] = nil
    if state.active then
        if not newSlot and previous and previous.lease == lease then return end
        if previous then clearVisual(previous) end
        parkedServerVIDs[serverVID] = nil
        active[serverVID] = state
    else
        if previous then clearVisual(previous) end
        local entry = owned[serverVID]
        if state.ghostId then
            local pose = state.pose and poseFromRow(state.pose)
            local veh = entry and not entry.parked and be:getObjectByID(entry.id)
            local live, dir
            if isVehicleActive(veh) and not parkingVehicles[entry.id]
                and not (previous and previous.launch and not previous.shown) then
                live, dir = veh:getPosition(), veh:getDirectionVector()
            end
            if pose and not (pose.speed >= 0 and pose.speed < math.huge) then pose.speed = 0 end
            if live and dir and live.z > -200 then
                local vel = veh:getVelocity()
                local speed = vel and vel:length()
                pose = { x = live.x, y = live.y, yaw = math.deg(math.atan2(dir.x, dir.y)) % 360,
                    speed = speed and speed < math.huge and speed or (pose and pose.speed or 0),
                    cfgIdx = pose and pose.cfgIdx or entry.cfgIdx }
            elseif pose then
                local record = mpRecord(serverVID)
                local owner = record and record.getOwner and record:getOwner()
                local ping = owner and owner.ping -- BeamMP's remote player ping is in milliseconds.
                if type(ping) == "number" and ping > 0 and ping < math.huge then
                    local lead = pose.speed * math.min(0.3, ping / 1000)
                    local angle = math.rad(pose.yaw)
                    pose.x, pose.y = pose.x + math.sin(angle) * lead, pose.y + math.cos(angle) * lead
                end
            end
            render.showGhost(state.ghostId, pose, true)
            deferPromotion(state.ghostId, 5)
        end
        active[serverVID] = nil
        if entry then
            if not entry.registered then spawnBackoff = 0 end
            entry.registered = true
            cancelPendingRev(entry.id, serverVID)
        end
        hideParked(serverVID, state.slotSeq)
    end
end

local function clear()
    for serverVID, state in pairs(active) do
        local veh = vehicle(serverVID)
        if veh then veh:setActive(0) end
        clearVisual(state)
    end
    for _, entry in pairs(owned) do
        local veh = be:getObjectByID(entry.id)
        if veh then
            if entry.driving then
                park(entry, veh)
            else
                restoreVehicleState(entry, veh)
            end
            veh:delete()
        end
    end
    if pending and not pending.serverVID then
        local veh = be:getObjectByID(pending.id)
        if veh then veh:delete() end
    end
    generation, pending, spawnRequest = nil, nil, nil
    spawnQuota, time, nextSpawn, nextScan, nextCap = 0, 0, 0, 0, 0
    spawnBackoff = 0
    availablePromotions, nextPromote, nextUrgentPromote, frame = 0, 0, 0, 0
    owned, active, parkedServerVIDs, requested = {}, {}, {}, {}
    parkingVehicles, pendingRev = {}, {}
    releasedVehicles, releasedServerVIDs, wakeServerVIDs = {}, {}, {}
    lastSlotSeq, lastLease, forgottenSlotSeq = {}, {}, {}
    catalog, heights, configRetry, nextConfig = DEFAULT_CATALOG, {}, {}, 1
end

local function selectConfig()
    local counts = {}
    for _, entry in pairs(owned) do counts[entry.cfgIdx] = (counts[entry.cfgIdx] or 0) + 1 end
    local best, least = nil, math.huge
    for offset = 0, #catalog - 1 do
        local index = (nextConfig + offset - 1) % #catalog + 1
        local weight = tonumber(catalog[index].weight) or 100
        local ratio = (counts[index] or 0) / math.max(1, weight)
        if ratio < least and time >= (configRetry[index] or 0) then best, least = index, ratio end
    end
    if best then nextConfig = best % #catalog + 1 end
    return best
end

local function spawnOne(pos, cfgIdx, token)
    local entry = catalog[cfgIdx]
    local path = "/vehicles/" .. entry.model .. "/" .. entry.config .. ".pc"
    local read, config = pcall(jsonReadFile, path)
    if not read or type(config) ~= "table" then return nil end
    if type(config.parts) == "table" then
        local settings = beamjoy_traffic.data
        beamjoy_traffic.preparePlateParts(config.parts, {
            shape = settings.plateShape,
            frontUsage = settings.plateFrontUsage,
            designId = settings.plateDesign,
        })
    end
    -- BeamMP sends the config separately from the actual plate text.
    config.beamjoyGhostTrafficSpawn = token
    config.licenseName = nil
    local p = vec3(pos.x, pos.y, pos.z - PARK_DEPTH)
    local ok, veh = pcall(spawn.spawnVehicle, entry.model, config, p, quat(0, 0, 0, 1), {
        autoEnterVehicle = false, cling = false,
        centeredPosition = false, removeWhenNoPositionFound = false,
    })
    if not ok or not veh then return nil end
    local id = veh:getID()
    beamjoy_vehicles.markVehicleAsAi(id)
    return { id = id, cfgIdx = cfgIdx, parking = p, untilTime = time + 20, registerAt = time }
end

local function backOffSpawn()
    spawnBackoff = math.min(30, math.max(5, 2 * spawnBackoff))
    nextSpawn = math.max(nextSpawn, time + spawnBackoff)
end

local function updateInventory(pos, canSpawn)
    local count = 0
    for serverVID, entry in pairs(owned) do
        if be:getObjectByID(entry.id) then count = count + 1 else owned[serverVID] = nil end
    end
    for serverVID, entry in pairs(owned) do
        if count <= spawnQuota then break end
        if not active[serverVID] then
            local veh = be:getObjectByID(entry.id)
            if veh then veh:delete() end
            if pending == entry then pending = nil end
            owned[serverVID], count = nil, count - 1
        end
    end
    if pending then
        local veh = be:getObjectByID(pending.id)
        local expired = time >= pending.untilTime
        if pending.registered then
            pending = nil
        elseif pending.denied or not veh or expired or count + (pending.serverVID and 0 or 1) > spawnQuota then
            if not pending.denied and (not veh or expired) then
                configRetry[pending.cfgIdx] = time + CONFIG_RETRY
                backOffSpawn()
            end
            if veh then veh:delete() end
            if pending.serverVID then owned[pending.serverVID] = nil end
            pending = nil
        else
            local mp = network()
            local record = mp and mp.getVehicleByGameID(pending.id)
            local serverVID = record and record.serverVehicleString
            local vid = serverVID and tonumber(serverVID:match("^%d+%-(%d+)$"))
            if vid and time >= pending.registerAt then
                local rel = releasedServerVIDs[serverVID]
                if rel and (rel.id ~= pending.id or (rel.veh and rel.veh ~= veh)) then
                    releasedServerVIDs[serverVID] = nil
                    wakeServerVIDs[serverVID] = nil
                end
                if not pending.parked then
                    park(pending, veh)
                    pending.serverVID, pending.parked = serverVID, true
                    -- A removal for the old slot may arrive before this registration is confirmed.
                    pending.previousSlotSeq = lastSlotSeq[serverVID]
                    owned[serverVID] = pending
                    parkedServerVIDs[serverVID] = veh
                end
                if not parkingVehicles[pending.id] then
                    pending.registerAt = time + 1
                    beamjoy_communications.send("ghostTrafficPoolRegister", generation, vid, pending.cfgIdx)
                end
            end
        end
        return
    end
    if count >= spawnQuota or not pos or not canSpawn or not network() then
        spawnRequest = nil
        return
    end
    if spawnRequest and time >= spawnRequest.deadline then spawnRequest = nil end
    if not spawnRequest and time >= nextSpawn then
        local cfgIdx = selectConfig()
        if not cfgIdx then return end
        nextSpawn = time + 1
        spawnRequestSeq = spawnRequestSeq + 1
        spawnRequest = { id = spawnRequestSeq, cfgIdx = cfgIdx, deadline = time + 5 }
        beamjoy_communications.send("ghostTrafficPoolRequestSpawn", generation, spawnRequestSeq, cfgIdx)
    end
    if spawnRequest and spawnRequest.token then
        local request = spawnRequest
        spawnRequest = nil
        pending = spawnOne(pos, request.cfgIdx, request.token)
        if not pending then
            configRetry[request.cfgIdx] = time + CONFIG_RETRY
            if log then log("W", "BeamJoy Ghost Traffic", "Could not spawn a pool vehicle") end
        end
    end
end

local function promotionPose(row)
    local p = poseFromRow(row)
    local angle = math.rad(p.yaw)
    local hx, hy = math.sin(angle), math.cos(angle)
    if not (math.abs(hx) <= 1 and math.abs(hy) <= 1 and math.abs(p.x) <= 1000000 and math.abs(p.y) <= 1000000) then return end
    local z, slope = surface(p.x, p.y, hx, hy, 25, true)
    if not z or not (math.abs(z) <= 1000000) then return end
    return p, z, hx, hy, slope
end

local function restHeight(entry, veh)
    local height = entry and heights[entry.cfgIdx]
    if height and height >= LEARN_MIN_H and height <= 1.2 then
        return height
    end
    if veh and veh.initialNodePosBB and type(veh.getInitialNodePosition) == "function"
        and type(veh.getRefNodeId) == "function" then
        local ok, ref = pcall(function() return veh:getInitialNodePosition(veh:getRefNodeId()) end)
        local minExt = veh.initialNodePosBB.minExtents
        if ok and ref and minExt and type(ref.z) == "number" and type(minExt.z) == "number" then
            local h = ref.z - minExt.z
            if h == h and h >= 0 and h <= 1.2 then
                if entry and h > 0.01 then heights[entry.cfgIdx] = h end
                return h
            end
        end
    end
    return 0
end

local function placeOnRoad(veh, p, z, hx, hy, entry, repair, slope)
    local sl = (type(slope) == "number" and slope == slope) and math.max(-0.25, math.min(0.25, slope)) or 0
    local q = quatFromDir(vec3(-hx, -hy, -sl), vec3(0, 0, 1))
    local h = restHeight(entry, veh)
    if repair then
        repairVehicle(entry, veh)
    else
        resetPhysics(veh)
    end
    veh:setPositionRotation(p.x, p.y, z + h, q.x, q.y, q.z, q.w)
end

local function learnPose(state, entry, veh)
    if not (state and entry and veh) or isWorn(entry, veh) then
        if state then state.steadySince, state.lastLearnSpeed = nil, nil end
        return
    end
    local vel = veh:getVelocity()
    local speed = vel and vel:length() or 0
    if speed ~= speed or speed < LEARN_MIN_SPEED then
        state.steadySince, state.lastLearnSpeed = nil, nil
        return
    end
    if state.lastLearnSpeed and math.abs(speed - state.lastLearnSpeed) > LEARN_MAX_DV then
        state.steadySince = nil
        state.lastLearnSpeed = speed
        return
    end
    state.lastLearnSpeed = speed
    local upZ = 1
    if type(veh.getDirectionVectorUp) == "function" then
        local up = veh:getDirectionVectorUp()
        if up and type(up.z) == "number" then
            if up.z < 0.9 then
                state.steadySince = nil
                return
            end
            upZ = up.z
        end
    end
    local p = veh:getPosition()
    local dir = veh:getDirectionVector()
    local len = dir and math.sqrt(dir.x * dir.x + dir.y * dir.y) or 0
    if not p or len < 0.9 then
        state.steadySince = nil
        return
    end
    local hx, hy = dir.x / len, dir.y / len
    local z = surface(p.x, p.y, hx, hy, 25, true)
    if not z or not (math.abs(z) <= 1000000) then
        state.steadySince = nil
        return
    end
    local measured = (p.z - z) / upZ
    if measured ~= measured or math.abs(measured) > 2.0 then
        state.steadySince = nil
        return
    end
    if not state.steadySince then
        state.steadySince = time
        return
    end
    if time - state.steadySince < LEARN_STEADY_TIME then
        return
    end
    local target = math.max(LEARN_MIN_H, math.min(LEARN_MAX_H, measured))
    local current = heights[entry.cfgIdx] or 0
    local nextH = current + (target - current) * LEARN_K
    heights[entry.cfgIdx] = math.max(LEARN_MIN_H, math.min(LEARN_MAX_H, nextH))
end

local function handoffPose(state, dt, cap)
    local row = state.pose
    local x, y, z, hx, hy, speed
    if render.getHandoffPose then x, y, z, hx, hy, speed = render.getHandoffPose(state.ghostId) end
    if x then
        -- The rendered pose already includes interpolation and snapshot age.
        local lead = math.min(1, math.max(0, math.min(speed, cap)) * dt)
        local lx, ly = x + hx * lead, y + hy * lead
        local roadZ, slope = surface(lx, ly, hx, hy, 25, true)
        if roadZ and math.abs(roadZ - z) < 1.5 then
            local visibleZ = z + math.max(-0.15, math.min(0.15, roadZ - z))
            return { x = lx, y = ly, speed = speed, cfgIdx = row[6] }, roadZ, hx, hy, slope, visibleZ
        end
        roadZ, slope = surface(x, y, hx, hy, 25, true)
        if roadZ then return { x = x, y = y, speed = speed, cfgIdx = row[6] }, roadZ, hx, hy, slope, z end
        return
    end
    return promotionPose(row)
end

local function setShell(state, x, y, z)
    local handoff = state.handoff
    if render.setShell then render.setShell(state.ghostId, x, y, z, handoff.hx, handoff.hy, handoff.cfgIdx) end
    handoff.lastX, handoff.lastY, handoff.lastZ = x, y, z
end

local function beginHandoff(state, veh, handoff)
    veh:setMeshAlpha(0, "")
    state.meshHidden, state.meshHiddenId, state.handoff = veh, veh:getID(), handoff
    setShell(state, handoff.x, handoff.y, handoff.z)
end

local function revealReal(state, veh)
    veh:setMeshAlpha(1, "")
    render.hideGhost(state.ghostId)
    state.meshHidden, state.meshHiddenId, state.handoff = nil, nil, nil
    state.shown, state.hidden, state.shownAt = true, true, time
end

local function wakeObserver(state, veh, dt)
    if type(state.ghostId) ~= "number" then return end
    local p, z, hx, hy, slope, visibleZ = handoffPose(state, dt, math.huge)
    if not p then return end
    local _, paintIdx = pickPaint(state.ghostId)
    if observerPainted[veh] ~= paintIdx and paintCar(nil, veh, state.ghostId) then
        observerPainted[veh] = paintIdx
    end
    local current = veh:getPosition()
    local handoff = {
        x = p.x, y = p.y, z = visibleZ or z, hx = hx, hy = hy, speed = p.speed, slope = slope,
        cfgIdx = p.cfgIdx, start = time, at = time + OBSERVER_HANDOFF_LIMIT,
    }
    if not isVehicleActive(veh) then veh:setActive(1) end
    beginHandoff(state, veh, handoff)
    if current and current.z < z - PARK_DEPTH / 2 then
        -- Wake an underground object once. Subsequent transforms belong to BeamMP.
        placeOnRoad(veh, p, z, hx, hy, nil, nil, slope)
    end
    markRemoteAi(veh)
    return true
end

local function updateShell(state, x, y, z)
    local handoff = state.handoff
    local t = math.min(1, (time - handoff.start) / PROMOTE_DELAY)
    setShell(state, handoff.x + (x - handoff.x) * t, handoff.y + (y - handoff.y) * t, handoff.z + (z - handoff.z) * t)
end

local function promoteOwner(state, entry, veh, dt)
    local p, z, hx, hy, slope, visibleZ = handoffPose(state, dt, 25)
    if not p then return end
    local startZ = visibleZ or z
    local distance = math.max(0, math.min(25, p.speed)) * PROMOTE_DELAY
    local x, y = p.x + hx * distance, p.y + hy * distance
    local roadZ, roadSlope = surface(x, y, hx, hy, 25, true)
    local target = p
    if roadZ and math.abs(roadZ - z) < 1.5 then
        target, z, slope = { x = x, y = y }, roadZ, roadSlope
    end
    cancelPendingRev(entry.id, state.serverVID)
    if entry.driving then
        extensions.gameplay_traffic.removeTraffic(entry.driving)
        entry.driving = nil
    end
    veh:setActive(1)
    beginHandoff(state, veh, {
        x = p.x, y = p.y, z = startZ,
        hx = hx, hy = hy, cfgIdx = p.cfgIdx or entry.cfgIdx, start = time,
    })
    local worn = isWorn(entry, veh)
    placeOnRoad(veh, target, z, hx, hy, entry, worn, slope)
    paintCar(entry, veh, state.ghostId)
    entry.parked = false
    state.shown, state.shownAt, state.wornAsked = false, nil, nil
    state.learnAt, state.lastLearnSpeed, state.steadySince = nil, nil, nil
    state.launch = {
        at = time + PROMOTE_DELAY, x = target.x, y = target.y,
        hx = hx, hy = hy, speed = p.speed, roadZ = z, slope = slope,
    }
end

local function finishPromotion(state, entry, veh, p)
    local launch = state.launch
    local speed = launch.speed or 0
    if p and launch.roadZ and heights[entry.cfgIdx] == nil then
        local settledH = p.z - launch.roadZ
        if settledH == settledH and settledH > 0.01 and settledH <= 1.2 then
            heights[entry.cfgIdx] = settledH
        end
    end
    local appliedSpeed = 0
    if p and speed == speed and math.abs(speed) < math.huge then
        -- Keep the owner's 25 m/s ceiling until the two-client in-game measurements.
        speed = math.max(0, math.min(speed, 25))
        local hx, hy = launch.hx, launch.hy
        appliedSpeed = speed
        local function dampFor(ox, oy, ovx, ovy)
            local dx, dy = ox - p.x, oy - p.y
            local ahead = dx * hx + dy * hy
            if not (ahead > 0 and ahead < 32 and math.abs(dx * hy - dy * hx) < 3.2) then return end

            local leaderSpeed = 0
            if ovx and ovy and math.abs(ovx) < math.huge and math.abs(ovy) < math.huge then
                local forward = ovx * hx + ovy * hy
                local across = math.abs(ovx * hy - ovy * hx)
                if forward > 0 and across <= forward * 0.25 then
                    leaderSpeed = math.min(speed, forward)
                end
            end
            -- Keep the stationary-obstacle limit on closing speed. Allow matching the
            -- leader's speed from 15 m, tapering that allowance to zero at 8 m.
            local closingFactor = math.max(0, (ahead - 16) / 16)
            local followingFactor = math.max(0, math.min(1, (ahead - 8) / 7))
            local limit = (speed - leaderSpeed) * closingFactor + leaderSpeed * followingFactor
            appliedSpeed = math.min(appliedSpeed, limit)
        end
        for _, other in ipairs(collectVehicles(true, veh:getID())) do
            dampFor(other.x, other.y, other.vx, other.vy)
        end
        if render and render.nearby then
            for _, ghost in ipairs(render.nearby(p, 34)) do
                if ghost.id ~= state.ghostId then
                    local pose = ghost.pose
                    local vx, vy
                    if type(pose.speed) == "number" and pose.speed > 0 and pose.speed < math.huge
                        and type(pose.yaw) == "number" and math.abs(pose.yaw) < math.huge then
                        local angle = math.rad(pose.yaw)
                        vx, vy = math.sin(angle) * pose.speed, math.cos(angle) * pose.speed
                    end
                    dampFor(pose.x, pose.y, vx, vy)
                end
            end
        end
        local sl = (type(launch.slope) == "number" and launch.slope == launch.slope)
            and math.max(-0.25, math.min(0.25, launch.slope)) or 0
        local fl = math.sqrt(1 + sl * sl)
        local vx = hx * appliedSpeed / fl
        local vy = hy * appliedSpeed / fl
        local vz = sl * appliedSpeed / fl
        veh:applyClusterVelocityScaleAdd(veh:getRefNodeId(), 0, vx, vy, vz)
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
    local qCmd = quietCmd()
    local sCmd = spinCmd(appliedSpeed)
    local hCmd = holdCmd(appliedSpeed)
    local prepCmd = qCmd .. sCmd .. hCmd .. string.format(WORN_CMD, WORN_DAMAGE)
    if prepCmd ~= "" then veh:queueLuaCommand(prepCmd) end
    entry.quieted = qCmd ~= "" or nil
    entry.holdOff = hCmd ~= "" or nil
    veh:queueLuaCommand('ai.setMode("traffic")')
    revLater(state.serverVID, id, appliedSpeed)
    revealReal(state, veh)
    entry.driving = id
    beamjoy_communications.send("ghostTrafficPromoteAck", generation, state.ghostId, state.serverVID, state.lease, launch.roadZ)
end

local function roadPosition(veh)
    local p = veh:getPosition()
    if not p or not (math.abs(p.x) <= 1000000 and math.abs(p.y) <= 1000000 and math.abs(p.z) <= 1000000)
        or (p.x == 0 and p.y == 0 and p.z == 0) then return end
    -- A remote object can exist and still be at the nonzero underground parking position.
    local z = surface(p.x, p.y, 0, 0, 40, false)
    if z and math.abs(p.z - z) < 50 then return p end
end

local function nearObserverShell(p, z, x, y, shellZ)
    local dx, dy = p.x - x, p.y - y
    return dx * dx + dy * dy <= 1 and math.abs(z - shellZ) <= 0.3
end

local function updateObserver(state, veh, dt)
    local p = isVehicleActive(veh) and roadPosition(veh)
    local realZ = p and p.z - restHeight(nil, veh)
    local handoff = state.handoff
    if not handoff then
        if p then revealReal(state, veh) end
        return
    end
    if time >= handoff.at then
        local x, y, z = handoff.lastX, handoff.lastY, handoff.lastZ
        if not p then
            clearVisual(state)
            state.handoff = nil
        elseif time >= handoff.at + OBSERVER_HANDOFF_LIMIT or nearObserverShell(p, realZ, x, y, z) then
            revealReal(state, veh)
        else
            -- The ghost track can be frozen at promotion. Follow BeamMP with the shell for a short grace period.
            local dx, dy = p.x - x, p.y - y
            local distance = math.sqrt(dx * dx + dy * dy)
            local fraction = math.min(1, math.min(1, 8 * dt) / math.max(0.001, distance))
            local climb = math.min(0.15, 3 * dt)
            setShell(state, x + dx * fraction, y + dy * fraction, z + math.max(-climb, math.min(climb, realZ - z)))
        end
        return
    end
    local elapsed = math.min(time - handoff.start, OBSERVER_HANDOFF_LIMIT)
    local distance = handoff.speed * elapsed
    local hx, hy = handoff.hx, handoff.hy
    local x, y, z = handoff.x + distance * hx, handoff.y + distance * hy, handoff.z + distance * handoff.slope
    if p then
        local v = veh:getVelocity()
        local moving = v and v.x * hx + v.y * hy >= 1
        local dx, dy = p.x - x, p.y - y
        local forward = (p.x - handoff.lastX) * hx + (p.y - handoff.lastY) * hy
        if (handoff.speed < 1 or moving) and dx * dx + dy * dy <= 1
            and forward >= -0.25 and math.abs(realZ - handoff.lastZ) <= 0.15 then
            revealReal(state, veh)
            return
        end
        if moving then
            -- Close a small gap to the network position without moving the remote vehicle.
            local baseX, baseY = x, y
            local correction = math.min(1, 8 * dt / math.max(0.001, math.sqrt(dx * dx + dy * dy)))
            x, y = x + dx * correction, y + dy * correction
            local step = (x - handoff.lastX) * hx + (y - handoff.lastY) * hy
            if step < 0 then x, y = x - step * hx, y - step * hy end
            local heightShift = ((x - baseX) * hx + (y - baseY) * hy) * handoff.slope
            z = z + heightShift
            handoff.x, handoff.y = x - distance * hx, y - distance * hy
            handoff.z = handoff.z + heightShift
        end
    end
    setShell(state, x, y, z)
end

local function recoverVisual(state, entry)
    local localVeh = entry and be:getObjectByID(entry.id)
    if localVeh then
        restoreVehicleState(entry, localVeh)
    end
    cancelPendingRev(entry and entry.id, state and state.serverVID)
    clearVisual(state)
    state.handoff, state.launch, state.shown, state.shownAt = nil, nil, nil, nil
    state.vehicle, state.vehicleId, state.cap, state.capT = nil, nil, nil, nil
    state.learnAt, state.lastLearnSpeed, state.steadySince = nil, nil, nil
end

local function getPlayerVehId()
    if be and type(be.getPlayerVehicleID) == "function" then
        local id = be:getPlayerVehicleID(0)
        if id and id >= 0 then return id end
    end
    if be and type(be.getPlayerVehicle) == "function" then
        local pv = be:getPlayerVehicle(0)
        if pv and pv.getID then
            local id = pv:getID()
            if id and id >= 0 then return id end
        end
    end
    return nil
end

local function releasePlayerVehicle()
    local pid = getPlayerVehId()
    if not pid then return end
    local veh = be:getObjectByID(pid)
    if veh and releasedVehicles[pid] == veh then return end
    local foundServerVID, foundEntry
    for serverVID, entry in pairs(owned) do
        if entry.id == pid then
            foundServerVID, foundEntry = serverVID, entry
            break
        end
    end
    if not foundEntry and pending and pending.id == pid then
        foundEntry = pending
        foundServerVID = pending.serverVID
        if not foundServerVID then
            local mp = network()
            local record = mp and mp.getVehicleByGameID and mp.getVehicleByGameID(pid)
            foundServerVID = record and record.serverVehicleString
        end
    end
    if not foundEntry then return end
    local state = foundServerVID and active[foundServerVID]
    if state then recoverVisual(state, foundEntry) end
    cancelPendingRev(pid, foundServerVID)
    if foundEntry.driving then
        extensions.gameplay_traffic.removeTraffic(foundEntry.driving)
        foundEntry.driving = nil
    end
    if veh then
        restoreVehicleState(foundEntry, veh)
        veh.playerUsable, veh.uiState = true, 1
        veh:setMeshAlpha(1, "")
        veh:queueLuaCommand('ai.setMode("disabled")')
    end
    local registry = beamjoy_vehicles
    local record = registry and registry.vehicles and registry.vehicles[pid]
    if record then record.isAi = false end
    if registry and registry.forcedAiVids then registry.forcedAiVids[pid] = nil end
    parkingVehicles[pid] = nil
    releasedVehicles[pid] = veh
    if foundServerVID then
        local fSeq = lastSlotSeq[foundServerVID]
        if fSeq ~= nil then
            forgottenSlotSeq[foundServerVID] = math.max(forgottenSlotSeq[foundServerVID] or 0, fSeq)
        end
        releasedServerVIDs[foundServerVID] = { id = pid, veh = veh }
        wakeServerVIDs[foundServerVID] = nil
        owned[foundServerVID] = nil
        active[foundServerVID] = nil
        parkedServerVIDs[foundServerVID] = nil
        local vid = tonumber(foundServerVID:match("^%d+%-(%d+)$"))
        if vid and generation then
            beamjoy_communications.send("ghostTrafficPoolForget", generation, vid)
        end
    end
    if pending == foundEntry or (pending and pending.id == pid) then
        pending = nil
    end
end

local function updateReal(dt)
    for serverVID, state in pairs(active) do
        local veh, entry = vehicle(serverVID), owned[serverVID]
        if state.vehicle and state.vehicle ~= veh then
            local previous = state.vehicle
            if be:getObjectByID(state.vehicleId) == previous then
                if entry then park(entry, previous) else previous:setActive(0) end
            end
            recoverVisual(state, entry)
        end
        if veh and not parkingVehicles[veh:getID()] then
            if not entry then
                if not state.vehicle then
                    if wakeObserver(state, veh, dt) then state.vehicle, state.vehicleId = veh, veh:getID() end
                elseif not state.shown then
                    updateObserver(state, veh, dt)
                end
            elseif not state.launch then
                state.vehicle, state.vehicleId = veh, veh:getID()
                if not state.launchFailed then promoteOwner(state, entry, veh, dt) end
            elseif not state.shown then
                local launch = state.launch
                local p = time >= launch.at and isVehicleActive(veh) and roadPosition(veh)
                local dx, dy = p and p.x - launch.x, p and p.y - launch.y
                if p and dx * dx + dy * dy <= 0.75 ^ 2
                    and math.abs(p.z - restHeight(entry, veh) - launch.roadZ) <= 1.2 then
                    finishPromotion(state, entry, veh, p)
                elseif time >= launch.at + 1.5 then
                    park(entry, veh)
                    entry.parked = true
                    recoverVisual(state, entry)
                    -- Wait for the server to end this lease before attempting another launch.
                    state.launchFailed = true
                else
                    updateShell(state, launch.x, launch.y, launch.roadZ)
                end
            elseif isVehicleActive(veh) then
                if not state.wornAsked and state.shownAt and time >= state.shownAt + 0.5 then
                    state.wornAsked = true
                    veh:queueLuaCommand(string.format(WORN_CMD, WORN_DAMAGE))
                end
                if time >= (state.learnAt or 0) then
                    state.learnAt = time + LEARN_INTERVAL
                    learnPose(state, entry, veh)
                end
            else
                state.steadySince, state.lastLearnSpeed = nil, nil
            end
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
        if not isReal and dot and dot < 0.55 then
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

local function updateCaps(getFrameVehicles)
    local targets
    for serverVID, state in pairs(active) do
        if owned[serverVID] and state.shown and state.vehicle and isVehicleActive(state.vehicle) then
            targets = targets or {}
            targets[#targets + 1] = state
        end
    end
    if not targets then return end
    local vehicles = getFrameVehicles()
    for _, state in ipairs(targets) do
        local veh = state.vehicle
        capReal(veh, state, veh:getPosition(), veh:getDirectionVector(), vehicles)
    end
end

-- Urgent candidates (on a collision course with the focus) skip the 16 m / 28 m spacing and are
-- only refused when the car bodies would physically overlap.
local OVERLAP_DIST, URGENT_SCORE = 4.2, 45

local function clearForPromotion(pose, vehicles, urgent)
    local angle = math.rad(pose.yaw or 0)
    local hx, hy = math.sin(angle), math.cos(angle)
    for _, other in ipairs(vehicles) do
        local dx, dy = other.x - pose.x, other.y - pose.y
        if urgent then
            if dx * dx + dy * dy < OVERLAP_DIST ^ 2 then return false end
        else
            if dx * dx + dy * dy < 16 ^ 2 then return false end
            local ahead = dx * hx + dy * hy
            local lateral = math.abs(dx * hy - dy * hx)
            if ahead > 0 and ahead < 28 and lateral < 3.2 and (other.speed or 0) < 1.5 then
                return false
            end
        end
    end
    return true
end

--- Promotion priority of a ghost for the focus (lower is more urgent), after the original
--- Ghost Traffic's real.lua: cars in the focus's path rank by time-to-contact, not distance.
---@param focus {x: number, y: number, fx: number, fy: number, vx: number, vy: number}
---@param dx number ghost - focus, X
---@param dy number ghost - focus, Y
---@param d number distance to the ghost
---@param gvx number ghost velocity X
---@param gvy number ghost velocity Y
local function relevance(focus, dx, dy, d, gvx, gvy)
    local fx, fy = focus.fx, focus.fy
    local along = dx * fx + dy * fy
    local lat = math.abs(dx * fy - dy * fx)
    local score, atBumper = d + 30, false
    local rvx, rvy = gvx - focus.vx, gvy - focus.vy
    if along > -7 and (lat < 4 or lat < 6 and along > 0) then
        local closing = -(rvx * fx + rvy * fy)
        score = math.max(0, along) - math.max(0, closing) * 3
        atBumper = lat < 4 and along >= 0 and along < 15 and closing > 0
    elseif lat < 7 and math.abs(along) < 10 then
        score = 8
    end
    -- The dot product is negative when the ghost's relative velocity closes the gap.
    local approach = dx * rvx + dy * rvy
    if math.abs(gvx) + math.abs(gvy) > 1 and approach < 0 then
        local ttc = (dx * dx + dy * dy) / -approach
        if ttc <= 2.5 then score = math.min(score, ttc * 10) end
    end
    return score, atBumper
end
M.relevance = relevance

---@return {x: number, y: number, fx: number, fy: number, vx: number, vy: number}
local function playerFocus(pos, ownVehicle)
    local focus = { x = pos.x, y = pos.y, fx = 0, fy = 1, vx = 0, vy = 0 }
    local pv = ownVehicle or getCurrentOwnVehicle(network())
    if not pv then return focus end
    local dir = type(pv.getDirectionVector) == "function" and pv:getDirectionVector()
    if dir and type(dir.x) == "number" and type(dir.y) == "number" then
        local length = math.sqrt(dir.x * dir.x + dir.y * dir.y)
        if length > 0 then focus.fx, focus.fy = dir.x / length, dir.y / length end
    end
    local vel = type(pv.getVelocity) == "function" and pv:getVelocity()
    if vel and type(vel.x) == "number" and type(vel.y) == "number" then
        focus.vx, focus.vy = vel.x, vel.y
    end
    return focus
end

local function scan(pos, ownVehicle, getFrameVehicles)
    for id, retry in pairs(requested) do
        if retry.normal <= time then requested[id] = nil end
    end
    local allowUrgent = time >= nextUrgentPromote
    local allowNormal = time >= nextPromote and availablePromotions > 0
    if allowUrgent or allowNormal then
        local vehicles = getFrameVehicles()
        local focus = playerFocus(pos, ownVehicle)
        local best, bestScore, bestUrgent, bestAtBumper
        for _, ghost in ipairs(render.nearby(pos, PROMOTE_DIST)) do
            local p = ghost.pose
            local angle, speed = math.rad(p.yaw or 0), p.speed or 0
            local score, atBumper = relevance(focus, p.x - pos.x, p.y - pos.y, math.sqrt(ghost.distance),
                math.sin(angle) * speed, math.cos(angle) * speed)
            local urgent = score < URGENT_SCORE
            local retry = requested[ghost.id]
            local eligible = urgent and allowUrgent and (not retry or time >= retry.urgent)
                or not urgent and allowNormal and not retry
            local higherPriority = not best or atBumper and not bestAtBumper
                or atBumper == bestAtBumper and score < bestScore
            if eligible and higherPriority and clearForPromotion(p, vehicles, urgent) then
                best, bestScore, bestUrgent, bestAtBumper = ghost, score, urgent, atBumper
            end
        end
        if best then
            deferPromotion(best.id, bestUrgent and URGENT_GHOST_COOLDOWN or GHOST_COOLDOWN)
            if bestUrgent then
                nextUrgentPromote = time + URGENT_PROMOTE_INTERVAL
            else
                nextPromote = time + PROMOTE_INTERVAL
            end
            beamjoy_communications.send("ghostTrafficPromote", generation, best.id, bestUrgent)
        end
    end
    for serverVID, state in pairs(active) do
        if owned[serverVID] and state.shown and state.vehicle then
            local veh = state.vehicle
            local p, dir = veh:getPosition(), veh:getDirectionVector()
            if p and dir and (p.x - pos.x) ^ 2 + (p.y - pos.y) ^ 2 > DEMOTE_DIST ^ 2
                and time >= (state.demoteAt or 0) then
                local vel = veh:getVelocity()
                local speed = vel and vel:length() or 0
                state.demoteAt = time + DEMOTE_COOLDOWN
                beamjoy_communications.send("ghostTrafficDemote", generation, state.ghostId,
                    round(p.x * 10), round(p.y * 10), round(math.deg(math.atan2(dir.x, dir.y))) % 360,
                    math.min(1000, round(speed * 10)))
            end
        end
    end
end

function M.start(gen, renderer)
    generation, render = gen, renderer
end

function M.setCatalog(entries)
    catalog, heights, configRetry, nextConfig = entries, {}, {}, 1
    spawnRequest = nil
end

local function updateDeferredWakes()
    for serverVID, wake in pairs(wakeServerVIDs) do
        if active[serverVID] or parkedServerVIDs[serverVID] then
            wakeServerVIDs[serverVID] = nil
        elseif wake.slotSeq and (lastSlotSeq[serverVID] or 0) > wake.slotSeq then
            wakeServerVIDs[serverVID] = nil
        else
            local veh = vehicle(serverVID)
            if veh then
                local id = veh.getID and veh:getID()
                if wake.id == nil or id == wake.id then
                    if id then parkingVehicles[id] = nil end
                    if not isVehicleActive(veh) then veh:setActive(1) end
                    releasedServerVIDs[serverVID] = { id = id, veh = veh }
                end
                wakeServerVIDs[serverVID] = nil
            end
        end
    end
end

-- Keep the third argument for callers using the previous signature.
function M.update(dt, pos, _, roadReady, canSpawn, ownVehicle)
    if not generation then return end
    time = time + dt
    frame = frame + 1
    releasePlayerVehicle()
    updatePendingRev()
    updateReal(dt)
    updateDeferredWakes()
    for id, parking in pairs(parkingVehicles) do
        if frame >= parking.after then
            if be:getObjectByID(id) == parking.vehicle then parking.vehicle:setActive(0) end
            parkingVehicles[id] = nil
        end
    end
    updateInventory(pos, canSpawn)
    local frameVehicles
    local function getFrameVehicles()
        if not frameVehicles then frameVehicles = collectVehicles(true) end
        return frameVehicles
    end
    if roadReady and pos and time >= nextCap then
        nextCap = time + CAP_INTERVAL
        updateCaps(getFrameVehicles)
    end
    if roadReady and pos and time >= nextScan then
        nextScan = time + 0.15
        scan(pos, ownVehicle, getFrameVehicles)
    end
    return frameVehicles
end

function M.getStatus(pos, canSpawn)
    if not generation or not pos or not network() then return end
    if pending then return "spawning" end
    if spawnQuota <= 0 or not canSpawn then return end
    local count = 0
    for _, entry in pairs(owned) do
        if be:getObjectByID(entry.id) then count = count + 1 end
        if count >= spawnQuota then return end
    end
    return "spawning"
end

function M.handlers()
    return {
        ghostTrafficPoolQuota = function(gen, count) if gen == generation then spawnQuota = count end end,
        ghostTrafficPoolSpawnPermit = function(gen, requestId, token)
            if gen == generation and spawnRequest and spawnRequest.id == requestId and type(token) == "string" then
                spawnRequest.token = token
            end
        end,
        ghostTrafficPoolDenied = function(gen)
            if gen ~= generation then return end
            spawnRequest = nil
            backOffSpawn()
            if pending and not pending.serverVID then pending.denied = true end
        end,
        ghostTrafficPoolAvailability = function(gen, count) if gen == generation then availablePromotions = count end end,
        ghostTrafficRealState = onRealState,
        ghostTrafficPoolRemove = function(gen, serverVID, ghostId, pose, forgotten, slotSeq)
            if gen ~= generation then return end
            local prev = active[serverVID]
            local entry = owned[serverVID]
            if slotSeq and (slotSeq < (lastSlotSeq[serverVID] or 0)
                or (entry and slotSeq <= math.max(entry.previousSlotSeq or 0, forgottenSlotSeq[serverVID] or 0))) then
                return
            end
            if prev then
                active[serverVID] = nil
                recoverVisual(prev, entry)
            end
            if entry then
                cancelPendingRev(entry.id, serverVID)
                if forgotten then
                    local localVeh = be:getObjectByID(entry.id)
                    if localVeh then restoreVehicleState(entry, localVeh) end
                    owned[serverVID] = nil
                    if pending == entry then pending = nil end
                end
            end
            parkedServerVIDs[serverVID] = nil
            if forgotten then
                local fSeq = slotSeq or lastSlotSeq[serverVID]
                if fSeq ~= nil then
                    forgottenSlotSeq[serverVID] = math.max(forgottenSlotSeq[serverVID] or 0, fSeq)
                end
                local record = mpRecord(serverVID)
                local recordId = record and record.gameVehicleID and record.gameVehicleID > 0 and record.gameVehicleID or nil
                local remoteVeh = vehicle(serverVID)
                if remoteVeh then
                    local remoteId = remoteVeh.getID and remoteVeh:getID()
                    if remoteId then parkingVehicles[remoteId] = nil end
                    releasedServerVIDs[serverVID] = { id = remoteId, veh = remoteVeh }
                    wakeServerVIDs[serverVID] = nil
                    if not isVehicleActive(remoteVeh) then
                        remoteVeh:setActive(1)
                    end
                else
                    if recordId then
                        releasedServerVIDs[serverVID] = { id = recordId }
                    elseif not releasedServerVIDs[serverVID] then
                        releasedServerVIDs[serverVID] = {}
                    end
                    wakeServerVIDs[serverVID] = { id = recordId, slotSeq = fSeq }
                end
                local targetGhost = ghostId or (prev and prev.ghostId)
                if targetGhost and render then
                    render.showGhost(targetGhost, pose and poseFromRow(pose))
                    deferPromotion(targetGhost, 5)
                end
            end
        end,
    }
end

M.clear = clear
M.setSettings = function(settings)
    local distance = settings and settings.ghostPromoteDist
    PROMOTE_DIST = distance or 95
    DEMOTE_DIST = distance and math.max(distance + 25, math.floor(distance * 1.35 + 0.5)) or 135
end
M.collectVehicles = collectVehicles
M.getOwnPlayerVehicle = getOwnPlayerVehicle
M.onRealWorn = onRealWorn
M.ownsLocal = function(id)
    if pending and pending.id == id then return true end
    for _, entry in pairs(owned) do
        if entry.id == id then return true end
    end
    return false
end
return M
