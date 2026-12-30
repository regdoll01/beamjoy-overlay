-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local DEFAULT_CATALOG = { { model = "simple_traffic", config = "vivace_base" } }
local catalog = DEFAULT_CATALOG
local ACK_TIMEOUT, COOLDOWN, URGENT_COOLDOWN = 3, 5, 1.5
local SPAWN_TIMEOUT = 20
local PAUSE_RETRY_INTERVAL = 1
local generation, host, ready, foci, clock
local activeLimit, poolLimit, perPlayerLimit, promoteDist, demoteDist
local vehicles, quotas, occupied, cooldowns = {}, {}, {}, {}
local spawnPermits, permitSeq = {}, 0
local lease, freeSlots, slotSeq = 0, nil, 0

local function now()
    return clock:GetCurrent()
end

local function finite(n, bound)
    return type(n) == "number" and math.abs(n) <= bound
end

local function distanceSquared(pos, pose)
    return (pos[1] - pose[2] / 10) ^ 2 + (pos[2] - pose[3] / 10) ^ 2
end

local function send(pid, event, ...)
    communications_tx.sendToPlayer(pid, event, generation, ...)
end

local function pauseSimulation(slot, time)
    slot.nextPauseAt = time + PAUSE_RETRY_INTERVAL
    send(host, "ghostTrafficSimPause", slot.ghostId, slot.lastPose or slot.pose)
end

local function reconcileMissingPause(id)
    local slot = occupied[id]
    if not host or not slot then return end
    local time = now()
    if time >= slot.nextPauseAt then pauseSimulation(slot, time) end
end

local function realState(slot, active, pid, pose)
    send(pid or communications_tx.ALL_PLAYERS, "ghostTrafficRealState", {
        ghostId = slot.ghostId, serverVID = slot.serverVID, ownerPID = slot.pid,
        active = active, pose = pose, lease = slot.lease, slotSeq = slot.slotSeq,
    })
end

local function slotCounts()
    local counts = {}
    for _, slot in pairs(vehicles) do
        if slot.generation == generation then counts[slot.pid] = (counts[slot.pid] or 0) + 1 end
    end
    return counts
end

local function isIdle(slot, counts)
    return slot.generation == generation and slot.registered and not slot.ghostId
        and foci[slot.pid] ~= nil and counts[slot.pid] <= (quotas[slot.pid] or 0)
end

local function countOccupied()
    local count = 0
    for _ in pairs(occupied) do count = count + 1 end
    return count
end

local function countActive(pid)
    local count = 0
    for _, slot in pairs(occupied) do
        if slot.activePID == pid then count = count + 1 end
    end
    return count
end

local function publishAvailability(pid)
    local count = 0
    local capacity = activeLimit - countOccupied()
    if capacity > 0 then
        local counts = slotCounts()
        for _, slot in pairs(vehicles) do
            if isIdle(slot, counts) then count = count + 1 end
            if count == capacity then break end
        end
    end
    if count ~= freeSlots then
        freeSlots = count
        send(communications_tx.ALL_PLAYERS, "ghostTrafficPoolAvailability", count)
    elseif pid then
        send(pid, "ghostTrafficPoolAvailability", count)
    end
end

-- Keep existing inventory in the shared pool unless the limit shrinks.
-- Native spawns in flight and retiring cars still occupy capacity until BeamMP deletes them.
local function rebalance(readyPID)
    if not host then return end
    local ordered, targets, busy = {}, {}, {}
    local physical, totalCurrent = 0, 0
    for pid in pairs(ready) do
        ordered[#ordered + 1] = pid
        targets[pid], busy[pid] = 0, 0
    end
    if #ordered == 0 then return end
    table.sort(ordered, function(a, b)
        if ready[a] == ready[b] then return a < b end
        return ready[a] < ready[b]
    end)
    for _, slot in pairs(vehicles) do
        physical = physical + 1
        if slot.generation == generation and ready[slot.pid] then
            targets[slot.pid] = targets[slot.pid] + 1
            totalCurrent = totalCurrent + 1
            if slot.ghostId ~= nil then busy[slot.pid] = busy[slot.pid] + 1 end
        end
    end
    for _, pid in ipairs(ordered) do
        local target = foci[pid] and targets[pid] or 0
        totalCurrent = totalCurrent - (targets[pid] - target)
        targets[pid] = target
    end
    for _ = poolLimit + 1, totalCurrent do
        local most
        for _, pid in ipairs(ordered) do
            if targets[pid] > busy[pid] and (not most or targets[pid] >= targets[most]) then most = pid end
        end
        if not most then break end
        targets[most] = targets[most] - 1
    end
    for _ = physical + 1, poolLimit do
        local least
        for _, pid in ipairs(ordered) do
            if foci[pid] and (not least or targets[pid] < targets[least]) then
                least = pid
            end
        end
        if not least then break end
        targets[least] = targets[least] + 1
    end
    for _, pid in ipairs(ordered) do
        local quota = targets[pid]
        if quota ~= quotas[pid] then
            quotas[pid] = quota
            send(pid, "ghostTrafficPoolQuota", quota)
        end
    end
    publishAvailability(readyPID)
end

local function configure(maxReal, poolSize, perPlayer, distance)
    activeLimit, poolLimit, perPlayerLimit, promoteDist = maxReal, poolSize, perPlayer, distance
    demoteDist = math.max(promoteDist + 25, math.floor(promoteDist * 1.35 + 0.5))
end

local function setSettings(maxReal, poolSize, perPlayer, distance)
    local quotasChanged = poolLimit ~= poolSize
    local activeChanged = activeLimit ~= maxReal
    configure(maxReal, poolSize, perPlayer, distance)
    if quotasChanged then
        rebalance()
    elseif host and activeChanged then
        publishAvailability()
    end
end

local function readPose(slot, fallback)
    local ok, raw, err = pcall(MP.GetPositionRaw, slot.pid, slot.vid)
    local pos = ok and type(raw) == "table" and raw.pos
    if (err ~= nil and err ~= "") or type(pos) ~= "table" then return nil end
    local x, y, z = pos.x or pos[1], pos.y or pos[2], pos.z or pos[3]
    if not finite(x, 1000000) or not finite(y, 1000000) or not finite(z, 1000000)
        or (x == 0 and y == 0 and z == 0) then return nil end
    if not slot.lastPose and slot.roadZ and math.abs(slot.roadZ - z) > 60 then return nil end
    fallback = fallback or slot.lastPose or slot.pose
    local yaw, speed = fallback[4], fallback[5]
    local q = raw.rot
    if type(q) == "table" then
        local qx, qy, qz, qw = q.x or q[1], q.y or q[2], q.z or q[3], q.w or q[4]
        if finite(qx, 1) and finite(qy, 1) and finite(qz, 1) and finite(qw, 1) then
            yaw = math.floor(math.deg((math.atan2 or math.atan)(
                2 * (qw * qz - qx * qy), 2 * (qx ^ 2 + qz ^ 2) - 1)) + 0.5) % 360
        end
    end
    local v = raw.vel
    if type(v) == "table" then
        local vx, vy = v.x or v[1], v.y or v[2]
        if finite(vx, 1000) and finite(vy, 1000) then
            speed = math.min(1000, math.floor(math.sqrt(vx ^ 2 + vy ^ 2) * 10 + 0.5))
        end
    end
    return { fallback[1], math.floor(x * 10 + 0.5), math.floor(y * 10 + 0.5), yaw, speed, fallback[6] }
end

local function release(slot, pose, silent)
    local id = slot.ghostId
    local ghost = services_ghostTraffic.getSnapshot()[id]
    pose = pose or slot.lastPose or slot.pose
    if ghost then ghost.mode, ghost.pose = "GHOST", pose end
    occupied[id], cooldowns[id] = nil, now() + COOLDOWN
    if not silent then realState(slot, false, nil, pose) end
    if host then send(host, "ghostTrafficSimResume", id, pose[2], pose[3], pose[4], pose[5], pose[6]) end
    slot.ghostId, slot.deadline, slot.pose, slot.lastPose, slot.roadZ, slot.activePID = nil, nil, nil, nil, nil, nil
    return pose
end

local function reset(gen, hostPID, readyPlayers, positions, preservePoses, maxReal, poolSize, perPlayer, distance)
    if preservePoses then
        for id, slot in pairs(occupied) do
            local ghost = services_ghostTraffic.getSnapshot()[id]
            if ghost then
                ghost.mode = "GHOST"
                ghost.pose = (not slot.deadline and readPose(slot, slot.lastPose or slot.pose)) or slot.lastPose or slot.pose
            end
        end
    end
    generation, host, ready, foci = gen, hostPID, readyPlayers, positions
    configure(maxReal, poolSize, perPlayer, distance)
    quotas, occupied, cooldowns, spawnPermits = {}, {}, {}, {}
    freeSlots = nil
    -- Keep native admissions across generation changes until deletion is confirmed.
    -- They cannot register or be picked for a new promotion.
    for _, slot in pairs(vehicles) do
        slot.ghostId, slot.deadline, slot.pose, slot.lastPose, slot.roadZ, slot.activePID = nil, nil, nil, nil, nil, nil
    end
end

local function setCatalog(gen, entries)
    if gen ~= generation then return end
    catalog = entries
end

local function authorized(ctxt, gen)
    return host and gen == generation and ctxt.sender and ready[ctxt.senderID]
end

local function hasCapacity(pid)
    if not (host and ready[pid] and foci[pid]) then return false end
    local owned, total = 0, 0
    for _, slot in pairs(vehicles) do
        total = total + 1
        if slot.pid == pid and slot.generation == generation then owned = owned + 1 end
    end
    return owned < (quotas[pid] or 0) and total < poolLimit
end

local function requestSpawn(ctxt, gen, requestId, cfgIdx)
    if not authorized(ctxt, gen) or not finite(requestId, 2147483647) or requestId < 1 or requestId % 1 ~= 0
        or not finite(cfgIdx, #catalog) or not catalog[cfgIdx] then return end
    local pid = ctxt.senderID
    if not hasCapacity(pid) then
        send(pid, "ghostTrafficPoolQuota", quotas[pid] or 0)
        send(pid, "ghostTrafficPoolDenied")
        return
    end
    local entry = catalog[cfgIdx]
    permitSeq = permitSeq + 1
    local permit = { token = generation .. ":" .. permitSeq, deadline = now() + SPAWN_TIMEOUT,
        cfgIdx = cfgIdx, model = entry.model, config = entry.config }
    spawnPermits[pid] = permit
    send(pid, "ghostTrafficPoolSpawnPermit", requestId, permit.token)
end

local function spawnToken(data)
    if type(data) == "table" and type(data.vcf) == "table" then
        return data.vcf.beamjoyGhostTrafficSpawn
    end
end

local function spawnPermit(pid, jbeam, token)
    local permit = spawnPermits[pid]
    if not permit or token ~= permit.token or jbeam ~= permit.model or now() >= permit.deadline
        or not hasCapacity(pid) then return end
    local entry = catalog[permit.cfgIdx]
    if entry and entry.model == permit.model and entry.config == permit.config then return permit end
end

local function denySpawn(player, jbeam, data, vid)
    local token = spawnToken(data)
    if token == nil then return false end
    local pid = player.playerID
    if finite(vid, 2147483647) and not vehicles[pid .. "-" .. vid] and spawnPermit(pid, jbeam, token) then return false end
    if host and ready[pid] then
        send(pid, "ghostTrafficPoolQuota", quotas[pid] or 0)
        send(pid, "ghostTrafficPoolDenied")
    end
    return true
end

local function admitSpawn(player, jbeam, data, vid)
    if not finite(vid, 2147483647) then return false end
    local pid = player.playerID
    local serverVID = pid .. "-" .. vid
    local token = spawnToken(data)
    local permit = token and spawnPermit(pid, jbeam, token)
    if not permit or vehicles[serverVID] then return false end
    spawnPermits[pid] = nil
    slotSeq = slotSeq + 1
    vehicles[serverVID] = { generation = generation, serverVID = serverVID, pid = pid, vid = vid,
        admittedAt = now(), slotSeq = slotSeq, cfgIdx = permit.cfgIdx, model = permit.model, config = permit.config }
    return true
end

local function register(ctxt, gen, vid, cfgIdx)
    if not authorized(ctxt, gen) or not finite(vid, 2147483647) or vid < 0 or vid % 1 ~= 0 then return end
    local slot = vehicles[ctxt.senderID .. "-" .. vid]
    if not slot or slot.generation ~= gen or slot.ghostId then return end
    if slot.registered then return realState(slot, false, slot.pid) end
    local own = MP.GetPlayerVehicles(ctxt.senderID)
    if type(own) ~= "table" or not (own[vid] or own[tostring(vid)]) then return end
    cfgIdx = cfgIdx or 1
    local entry = catalog[slot.cfgIdx]
    if cfgIdx ~= slot.cfgIdx or not entry or entry.model ~= slot.model or entry.config ~= slot.config then return end
    slot.registered = true
    realState(slot, false)
    publishAvailability()
end

-- A REAL slot is only preempted when it is far from every player and clearly farther than the
-- urgent ghost, and not freshly promoted (avoids flip-flopping slots).
local PREEMPT_MIN_AGE, PREEMPT_MIN_DIST, PREEMPT_MARGIN = 1, 15, 15

--- Picks the REAL slot to give back to the ghost sim for an urgent promotion, or nil.
local function findVictim(pid, ghostDist2, wantCfg, ownOnly)
    local time, victim, victimPose, victimRank, victimD2 = now(), nil, nil, nil, nil
    local margin = ghostDist2 <= PREEMPT_MIN_DIST ^ 2 and 8 or PREEMPT_MARGIN
    for _, slot in pairs(vehicles) do
        if slot.generation == generation and slot.ghostId and not slot.deadline
            and (not ownOnly or slot.activePID == pid)
            and occupied[slot.ghostId] == slot and time - (slot.promotedAt or 0) >= PREEMPT_MIN_AGE then
            local pose = readPose(slot)
            if pose then
                local minD2
                for _, pos in pairs(foci) do
                    local d2 = distanceSquared(pos, pose)
                    if not minD2 or d2 < minD2 then minD2 = d2 end
                end
                if minD2 and minD2 > PREEMPT_MIN_DIST ^ 2 and minD2 > ghostDist2 + margin ^ 2 then
                    -- A matching config outranks ownership, even when the owner has a farther slot.
                    local rank = (slot.cfgIdx == wantCfg and 2 or 0) + (slot.pid == pid and 1 or 0)
                    if not victim or rank > victimRank
                        or (rank == victimRank and (minD2 > victimD2
                            or (minD2 == victimD2 and slot.serverVID < victim.serverVID))) then
                        victim, victimPose, victimRank, victimD2 = slot, pose, rank, minD2
                    end
                end
            end
        end
    end
    return victim, victimPose
end

local function findIdle(pid, pose, wantCfg)
    local counts, best, bestRank, bestDistance = slotCounts(), nil, nil, nil
    for _, slot in pairs(vehicles) do
        if (not wantCfg or slot.cfgIdx == wantCfg) and isIdle(slot, counts) then
            local rank = slot.pid == pid and 1 or 0
            local distance = distanceSquared(foci[slot.pid], pose)
            if not best or rank > bestRank or rank == bestRank and
                (distance < bestDistance or (distance == bestDistance and slot.serverVID < best.serverVID)) then
                best, bestRank, bestDistance = slot, rank, distance
            end
        end
    end
    return best
end

local function promote(ctxt, gen, id, urgent)
    urgent = urgent == true
    if not authorized(ctxt, gen) or (freeSlots == 0 and not urgent) or not finite(id, 2147483647)
        or occupied[id] then return end
    local ghost = services_ghostTraffic.getSnapshot()[id]
    local pid, time = ctxt.senderID, now()
    local cooldownOffset = urgent and COOLDOWN - URGENT_COOLDOWN or 0
    if not ghost or ghost.mode ~= "GHOST" or time < (cooldowns[id] or 0) - cooldownOffset then
        return
    end
    services_ghostTraffic.refreshFoci()
    local focus = foci[pid]
    if not focus then return end
    local ghostDist2 = distanceSquared(focus, ghost.pose)
    local maxDistance = urgent and promoteDist + 15 or promoteDist
    if ghostDist2 >= maxDistance ^ 2 then return end

    local wantCfg = (ghost.pose[6] and ghost.pose[6] >= 1) and ghost.pose[6] or 1
    local playerFull = countActive(pid) >= perPlayerLimit
    local canActivate = countOccupied() < activeLimit and not playerFull
    local best = canActivate and findIdle(pid, ghost.pose, wantCfg)
    if not best then
        if not urgent then return end
        local victimPose
        best, victimPose = findVictim(pid, ghostDist2, wantCfg, playerFull)
        if canActivate and (not best or best.cfgIdx ~= wantCfg) then
            local idle = findIdle(pid, ghost.pose)
            if idle then best, victimPose = idle, nil end
        end
        if not best then return end
        if victimPose then release(best, victimPose) end
    end
    local pose = ghost.pose
    if best.cfgIdx ~= wantCfg then
        pose = { pose[1], pose[2], pose[3], pose[4], pose[5], best.cfgIdx }
    end
    lease = lease + 1
    best.ghostId, best.deadline, best.pose, best.lease = id, time + ACK_TIMEOUT, pose, lease
    best.promotedAt, best.activePID = time, pid
    occupied[id], ghost.mode = best, "PROMOTING"
    pauseSimulation(best, time)
    realState(best, true, nil, best.pose)
    publishAvailability()
end

local function acknowledge(ctxt, gen, id, serverVID, token, roadZ)
    if not authorized(ctxt, gen) or not finite(id, 2147483647) then return end
    local slot = occupied[id]
    if not slot or slot.pid ~= ctxt.senderID or slot.serverVID ~= serverVID or
        slot.lease ~= token or not slot.deadline or now() >= slot.deadline then return end
    slot.deadline, slot.roadZ = nil, finite(roadZ, 1000000) and roadZ or nil
    services_ghostTraffic.setGhostMode(id, "REAL")
end

local function checkDistance(slot, fallback)
    local pose = readPose(slot, fallback or slot.lastPose or slot.pose)
    if not pose then return end
    slot.lastPose = pose
    if not next(foci) then return end
    for _, pos in pairs(foci) do
        if distanceSquared(pos, pose) <= demoteDist ^ 2 then return end
    end
    release(slot, pose)
end

local function demote(ctxt, gen, id, x, y, yaw, speed)
    if not authorized(ctxt, gen) or not finite(id, 2147483647) then return end
    local slot = occupied[id]
    if not slot or slot.pid ~= ctxt.senderID or slot.deadline then return end
    services_ghostTraffic.refreshFoci()
    local fallback
    if finite(x, 10000000) and finite(y, 10000000) and finite(yaw, 359) and yaw >= 0
        and finite(speed, 1000) and speed >= 0 and yaw % 1 == 0 and speed % 1 == 0 then
        fallback = { id, x, y, yaw, speed, slot.pose[6] }
    end
    checkDistance(slot, fallback)
    publishAvailability()
end

local function slowUpdate(positions)
    foci = positions
    local time = now()
    for key, slot in pairs(vehicles) do
        -- A spawn can be vetoed by another BeamMP plugin after our admission hook.
        if slot.generation ~= generation or (not slot.registered and time - slot.admittedAt > 20) then
            local own = MP.GetPlayerVehicles(slot.pid)
            if not own or not (own[slot.vid] or own[tostring(slot.vid)]) then vehicles[key] = nil end
        end
    end
    if not host then return end
    for id, untilTime in pairs(cooldowns) do
        if time >= untilTime then cooldowns[id] = nil end
    end
    for _, slot in pairs(occupied) do
        if not slot.deadline then checkDistance(slot) end
    end
    rebalance()
end

local function remove(slot)
    if slot.generation == generation then
        if slot.ghostId then
            release(slot, not slot.deadline and readPose(slot, slot.lastPose or slot.pose) or nil)
        end
        send(communications_tx.ALL_PLAYERS, "ghostTrafficPoolRemove", slot.serverVID, nil, nil, false, slot.slotSeq)
    end
    vehicles[slot.serverVID] = nil
end

local function forget(ctxt, gen, vid)
    if not authorized(ctxt, gen) or not finite(vid, 2147483647) or vid < 0 or vid % 1 ~= 0 then return end
    local serverVID = ctxt.senderID .. "-" .. vid
    local slot = vehicles[serverVID]
    if not slot or slot.generation ~= gen or slot.pid ~= ctxt.senderID then return end
    local ghostId, pose
    if slot.ghostId then
        ghostId = slot.ghostId
        local measured = not slot.deadline and readPose(slot, slot.lastPose or slot.pose) or nil
        pose = release(slot, measured, true)
    end
    local seq = slot.slotSeq
    vehicles[serverVID] = nil
    local playerVehicle = ctxt.sender.vehicles and ctxt.sender.vehicles[vid]
    if playerVehicle and playerVehicle.isAi == true then
        playerVehicle.isAi = false
    end
    send(communications_tx.ALL_PLAYERS, "ghostTrafficPoolRemove", serverVID, ghostId, pose, true, seq)
    rebalance()
end

local function onVehicleDeleted(pid, vid)
    local slot = vehicles[pid .. "-" .. vid]
    if slot then remove(slot); rebalance() end
end

local function disconnect(pid)
    quotas[pid], spawnPermits[pid] = nil, nil
    for _, slot in pairs(vehicles) do
        if slot.pid == pid then remove(slot) end
    end
end

local function clientReady(pid)
    if not host then return end
    for _, slot in pairs(vehicles) do
        if slot.generation == generation and slot.registered then
            local pose = slot.ghostId and (slot.lastPose or slot.pose)
            realState(slot, pose ~= nil, pid, pose)
        end
    end
    rebalance(pid)
end

function M.onInit()
    clock = MP.CreateTimer()
    communications_rx.addHandler("ghostTrafficPoolRequestSpawn", requestSpawn)
    communications_rx.addHandler("ghostTrafficPoolRegister", register)
    communications_rx.addHandler("ghostTrafficPromote", promote)
    communications_rx.addHandler("ghostTrafficPromoteAck", acknowledge)
    communications_rx.addHandler("ghostTrafficDemote", demote)
    communications_rx.addHandler("ghostTrafficPoolForget", forget)
end

function M.onUpdate()
    if not next(occupied) then return end
    local time = now()
    local released = false
    for _, slot in pairs(occupied) do
        if slot.deadline and time >= slot.deadline then
            release(slot)
            released = true
        end
    end
    if released then publishAvailability() end
end

M.reset = reset
M.setCatalog = setCatalog
M.reconcileMissingPause = reconcileMissingPause
M.setSettings = setSettings
M.rebalance = rebalance
M.clientReady = clientReady
M.slowUpdate = slowUpdate
M.disconnect = disconnect
M.onVehicleDeleted = onVehicleDeleted
M.denySpawn = denySpawn
M.admitSpawn = admitSpawn
M.ownsVehicle = function(pid, vid) return vehicles[pid .. "-" .. vid] ~= nil end
return M
