local M = { dependencies = {
    "beamjoy_avalancheDiagnostics",
    "beamjoy_avalanchePlacement",
    "beamjoy_avalanchePropGhost",
    "beamjoy_avalanchePropPool",
} }
local current

-- ==== Constants & mutable runtime state ====
local PROP_HEALTH_INTERVAL_MS = 500
local PROP_STUCK_SPEED_MPS, PROP_STUCK_DURATION_MS = 0.3, 8000
local nextReleaseToken = 0
local RELEASE_ACK_TIMEOUT_MS = 3000
local PROP_CYCLE_RESET_TIMEOUT_MS = 5000
local PROP_CYCLE_RESET_ACK_RETRY_MS = 250
local PROP_CYCLE_COOLDOWN_MS = 1500

local function finiteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end
local function boundedReleaseSpeed(value)
    return finiteNumber(value) and value > 0 and value <= 100 and value or nil
end
local function usableVehicleID(value)
    return finiteNumber(value) and value >= 0 and value % 1 == 0
end

local function cleanup()
    beamjoy_avalancheDiagnostics.clearPendingSince()
    local old = current
    if not old then return true end
    old.ready = false
    beamjoy_avalanchePropPool.retire(current)
    local failed = false
    if old.prefabSpawned and not old.prefabRemoved then
        if type(removePrefab) == "function" then
            local ok, result = pcall(removePrefab, old.trackName)
            if ok and result ~= false then old.prefabRemoved = true
            else failed = true; beamjoy_avalancheDiagnostics.cleanupError("removePrefab", ok and "returned false" or result) end
        else
            failed = true; beamjoy_avalancheDiagnostics.cleanupError("removePrefab", "API unavailable")
        end
    end
    if old.builder and not old.trackRemoved then
        if type(old.builder.removeTrack) == "function" then
            local ok, result = pcall(old.builder.removeTrack)
            if ok and result ~= false then old.trackRemoved = true
            else failed = true; beamjoy_avalancheDiagnostics.cleanupError("builder.removeTrack", ok and "returned false" or result) end
        else
            failed = true; beamjoy_avalancheDiagnostics.cleanupError("builder.removeTrack", "API unavailable")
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
            beamjoy_avalancheDiagnostics.cleanupError("deletePadMesh", delOk and "returned false" or delRes)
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
            beamjoy_avalancheDiagnostics.cleanupError("reloadPadCollision", reloadOk and "returned false" or reloadRes)
        end
    end
    local propsRemoved = beamjoy_avalanchePropPool.pollRetiredProps(old)
    if failed or not propsRemoved then return false end
    current = nil
    return true
end

local function resetDiagnostic(entry)
    local context = { vid = entry.vid, cycle = entry.cycle, stage = entry.resetStage,
        reason = entry.resetStage, resetAck = entry.resetAck == true }
    local pad = entry.padPoint
    if pad then
        if finiteNumber(pad.surfaceZ) then context.surfaceZ = pad.surfaceZ end
        if finiteNumber(pad.z) then context.z = pad.z end
    end
    local position = entry.object and beamjoy_avalanchePropPool.propPosition(entry.object)
    if position then
        context.pos = { x = position.x, y = position.y, z = position.z }
        if pad and finiteNumber(pad.x) and finiteNumber(pad.y) then
            context.delta = math.sqrt((position.x - pad.x) ^ 2 + (position.y - pad.y) ^ 2)
        end
    end
    local speed = entry.object and beamjoy_avalanchePlacement.frozenVelocity(entry.object)
    if finiteNumber(speed) then context.speed = speed end
    return context
end

-- ==== Transform, release impulse & cycle reset ====
local function moveRegisteredProp(entry, destination, callback)
    local object, registry, identity = beamjoy_avalanchePropPool.registeredProp(current, entry)
    if not object then return false, beamjoy_avalancheDiagnostics.identityFailureCode(identity) end
    if not registry then return false, "prop_sync_pending" end
    if not destination or not finiteNumber(destination.x) or not finiteNumber(destination.y)
        or not finiteNumber(destination.z) then return false, "prop_transform_invalid" end
    local ok, result = pcall(function()
        local direction = beamjoy_avalanchePlacement.propDirection(current)
        local moved = beamjoy_vehicles.setVehiclePositionRotation(object,
            vec3(destination.x, destination.y, destination.z),
            vec3(-direction.x, -direction.y, 0), vec3(0, 0, 1),
            { cling = false, safe = false, preserveRefNode = true })
        if moved == false then return false end
        local cleared = object:applyClusterVelocityScaleAdd(object:getRefNodeId(), 0, 0, 0, 0)
        return cleared ~= false
    end)
    if not ok or result == false then return false, "prop_transform_failed", beamjoy_avalancheDiagnostics.boundedError(result) end
    if callback then
        local queued, err = pcall(function() object:queueLuaCommand(callback) end)
        if not queued then return false, "prop_transform_ack_command_failed", beamjoy_avalancheDiagnostics.boundedError(err) end
    end
    return true
end

local function applyPropReleaseImpulse(record, entry, profileOverride)
    local profile = profileOverride or record.propProfile
    local overrideSpeed = boundedReleaseSpeed(entry.releaseSpeed)
    local speed = overrideSpeed or (type(profile) == "table" and profile.releaseSpeed or nil)
    if not finiteNumber(speed) or speed <= 0 or speed > 100 then
        return true -- Missing or unknown route profiles keep the normal gravity-only release.
    end
    local release = entry.releaseAttempt
    if entry.releaseAck ~= true or not release or release.sessionId ~= record.sessionId
        or release.round ~= record.propsRound or release.epoch ~= record.propsEpoch
        or release.cycle ~= (entry.cycle or 1)
        or release.vid ~= entry.vid or release.object ~= entry.object then
        return false, "prop_release_confirmation_invalid"
    end
    local attempt = entry.releaseImpulseAttempt
    if attempt then
        if attempt.sessionId == record.sessionId and attempt.round == record.propsRound
            and attempt.epoch == record.propsEpoch
            and attempt.vid == entry.vid and attempt.object == entry.object
            and attempt.cycle == (entry.cycle or 1) then
            return false, "prop_impulse_already_attempted"
        end
        if attempt.sessionId ~= record.sessionId or attempt.round ~= record.propsRound
            or attempt.epoch ~= record.propsEpoch or attempt.vid ~= entry.vid
            or attempt.object ~= entry.object or (attempt.cycle or 0) >= (entry.cycle or 1) then
            return false, "prop_impulse_identity_changed"
        end
    end
    -- Mark before entering the engine API: an exception or ambiguous result must never be retried.
    entry.releaseImpulseAttempt = {
        sessionId = record.sessionId, round = record.propsRound, epoch = record.propsEpoch,
        cycle = entry.cycle or 1, vid = entry.vid, object = entry.object,
    }
    local object, registry, identity = beamjoy_avalanchePropPool.registeredProp(current, entry)
    if not object or not registry or identity == "pending" then
        return false, identity == "pending" and "prop_registration_lost_after_release"
            or beamjoy_avalancheDiagnostics.identityFailureCode(identity or "prop_registration_locality_invalid")
    end
    if registry.isLocal ~= true or registry.type ~= beamjoy_vehicles.TYPES.PROP
        or registry.veh ~= entry.object then
        return false, "prop_registration_locality_invalid"
    end
    local velocity = type(profile) == "table" and type(profile.releaseVelocity) == "table"
        and profile.releaseVelocity or nil
    local vx, vy, vz
    if overrideSpeed then
        local dx, dy, dz
        if velocity and finiteNumber(velocity.x) and finiteNumber(velocity.y) and finiteNumber(velocity.z)
            and velocity.x * velocity.x + velocity.y * velocity.y + velocity.z * velocity.z > 0 then
            dx, dy, dz = velocity.x, velocity.y, velocity.z
        else
            dx, dy, dz = -record.route.forward.x, -record.route.forward.y, 0
        end
        local length = math.sqrt(dx * dx + dy * dy + dz * dz)
        if not finiteNumber(length) or length == 0 then return false, "prop_impulse_direction_invalid" end
        vx, vy, vz = dx / length * speed, dy / length * speed, dz / length * speed
    elseif velocity and finiteNumber(velocity.x) and finiteNumber(velocity.y) and finiteNumber(velocity.z) then
        vx, vy, vz = velocity.x, velocity.y, velocity.z
    else
        vx, vy, vz = -record.route.forward.x * speed, -record.route.forward.y * speed, 0
    end
    local ok, result = pcall(function()
        local refNodeId = entry.object:getRefNodeId()
        return entry.object:applyClusterVelocityScaleAdd(refNodeId, 1, vx, vy, vz)
    end)
    if not ok then return false, "prop_impulse_failed", beamjoy_avalancheDiagnostics.boundedError(result) end
    if result == false then return false, "prop_impulse_result_ambiguous" end
    return true
end

local function matchesPropAttempt(record, entry, attempt, round, epoch, cycle, numericAttemptFields)
    if not attempt then return false end
    local attemptRound = attempt.round
    local attemptEpoch = attempt.epoch
    local attemptCycle = attempt.cycle
    if numericAttemptFields then
        attemptRound = tonumber(attemptRound)
        attemptEpoch = tonumber(attemptEpoch)
        attemptCycle = tonumber(attemptCycle)
    end
    return attempt.sessionId == record.sessionId
        and attempt.round == record.propsRound and attempt.epoch == record.propsEpoch
        and tonumber(round) == attemptRound and tonumber(epoch) == attemptEpoch
        and tonumber(cycle) == attemptCycle and attempt.cycle == (entry.cycle or 1)
        and attempt.vid == entry.vid and attempt.object == entry.object
end

function M.onPropReleaseAck(vehicleId, token, round, epoch, cycle)
    local record = current
    if not record or not usableVehicleID(vehicleId) or not usableVehicleID(token) then return false end
    for _, entry in ipairs(record.props or {}) do
        if entry.vid == vehicleId and entry.releaseToken == token then
            local attempt = entry.releaseAttempt
            if not matchesPropAttempt(record, entry, attempt, round, epoch, cycle, true) then
                entry.releaseAckRejected = true
                return false
            end
            local object, registry, identity = beamjoy_avalanchePropPool.registeredProp(current, entry)
            if object ~= entry.object or not registry or identity == "pending" then
                entry.releaseAckRejected = true
                return false
            end
            -- An accepted duplicate may arrive after physics has moved the prop.
            if entry.releaseAck == true then return true end
            local position = beamjoy_avalanchePropPool.propPosition(object)
            local target = entry.spawnPoint
            if not position or not target or (position.x - target.x) ^ 2
                + (position.y - target.y) ^ 2 + (position.z - target.z) ^ 2 > 4 then
                entry.releaseAckRejected = true
                return false
            end
            local receivedAt = GetCurrentTimeMillis()
            if type(receivedAt) ~= "number" or type(entry.releaseQueuedAtMs) ~= "number"
                or receivedAt - entry.releaseQueuedAtMs >= RELEASE_ACK_TIMEOUT_MS then
                beamjoy_avalancheDiagnostics.propFailure(record, "prop_release_ack_timeout", { vid = entry.vid, phase = "ACTIVE" })
                beamjoy_avalanchePropPool.retire(current)
                return false
            end
            entry.releaseAck = true
            local profile = record.propProfile
            local impulseApplied, impulseCode, impulseDetail = applyPropReleaseImpulse(record, entry, profile)
            if not impulseApplied then
                beamjoy_avalancheDiagnostics.propFailure(record, impulseCode, { vid = entry.vid, phase = "ACTIVE", cycle = entry.cycle,
                    detail = impulseDetail })
                beamjoy_avalanchePropPool.retire(current)
                return false
            end
            entry.releaseComplete = true
            entry.status = "RELEASED"
            beamjoy_avalanchePropGhost.startAvalanchePropGhost(entry, record.propGhostSec or 3)
            return true
        end
    end
    return false
end

local function poolInitiallyReleased(record)
    for _, entry in ipairs(record.props or {}) do
        if not entry.releaseComplete or entry.status ~= "RELEASED" then return false end
    end
    return true
end

function M.requestPropCycleReset(state, vehicleId)
    local record = current
    if not record or type(state) ~= "table" or state.phase ~= "ACTIVE"
        or state.sessionId ~= record.sessionId or tonumber(state.round) ~= tonumber(record.propsRound)
        or tonumber(state.epoch) ~= tonumber(record.propsEpoch) or not record.propOwner
        or not usableVehicleID(tonumber(vehicleId)) then return false end
    for _, entry in ipairs(record.props or {}) do
        if entry.vid == tonumber(vehicleId) then
            if entry.status == "RESETTING" or entry.status == "COOLDOWN" then return true end
            if entry.status ~= "RELEASED" or not entry.releaseComplete then return false end
            local now = GetCurrentTimeMillis()
            if now - (entry.lastCycleResetAtMs or -math.huge) < PROP_CYCLE_COOLDOWN_MS then return false end
            local object, registry, identity = beamjoy_avalanchePropPool.registeredProp(current, entry)
            if object ~= entry.object or not registry or identity == "pending"
                or registry.isLocal ~= true or registry.type ~= beamjoy_vehicles.TYPES.PROP
                or registry.veh ~= entry.object then return false end
            entry.cycle = (entry.cycle or 1) + 1
            entry.status = "RESETTING"
            entry.resetStartedAtMs = now
            entry.resetDeadlineAtMs = now + PROP_CYCLE_RESET_TIMEOUT_MS
            entry.resetCommandQueued, entry.resetAck = false, false
            entry.resetStage, entry.resetAckQueuedAtMs = "cycle_reset_command_pending", nil
            entry.resetAttempt = nil
            entry.lastCycleResetAtMs = now
            entry.releaseToken, entry.releaseAttempt, entry.releaseAck = nil, nil, nil
            entry.releaseComplete, entry.releaseAckRejected = false, false
            entry.releaseQueuedAtMs, entry.releaseAtMs = nil, nil
            entry.stuckSample = nil
            entry.padStableSinceMs, entry.lastPadSampleMs = nil, nil
            record.propsReleased = false
            return true
        end
    end
    return false
end

function M.onPropCycleResetAck(vehicleId, token, round, epoch, cycle)
    local record = current
    if not record or not usableVehicleID(tonumber(vehicleId)) or not usableVehicleID(tonumber(token)) then
        return false
    end
    for _, entry in ipairs(record.props or {}) do
        if entry.vid == tonumber(vehicleId) and entry.resetAttempt and entry.resetAttempt.token == tonumber(token) then
            local attempt = entry.resetAttempt
            if entry.status ~= "RESETTING"
                or not matchesPropAttempt(record, entry, attempt, round, epoch, cycle) then return false end
            local object, registry, identity = beamjoy_avalanchePropPool.registeredProp(current, entry)
            if object ~= entry.object or not registry or identity == "pending"
                or registry.isLocal ~= true or registry.type ~= beamjoy_vehicles.TYPES.PROP
                or registry.veh ~= entry.object then
                entry.resetAckRejected = true
                return false
            end
            if entry.resetAck then return true end
            local receivedAt = GetCurrentTimeMillis()
            if type(receivedAt) ~= "number" or not entry.resetDeadlineAtMs
                or receivedAt >= entry.resetDeadlineAtMs then
                entry.resetAckRejected = true
                return false
            end
            entry.resetAck = true
            beamjoy_avalanchePropGhost.startAvalanchePropGhost(entry, record.propGhostSec or 3)
            return true
        end
    end
    return false
end

local function progressPropCycleReset(record, entry, now)
    if not entry.resetDeadlineAtMs or now >= entry.resetDeadlineAtMs then
        return false, "prop_cycle_reset_timeout"
    end
    if entry.resetAckRejected then return false, "prop_cycle_reset_ack_identity_invalid" end
    local object, registry, identity = beamjoy_avalanchePropPool.registeredProp(current, entry)
    if identity == "pending" then
        entry.resetStage = "network_registration_pending"
        return nil, entry.resetStage
    end
    if object ~= entry.object or not registry or registry.isLocal ~= true
        or registry.type ~= beamjoy_vehicles.TYPES.PROP or registry.veh ~= entry.object then
        return false, beamjoy_avalancheDiagnostics.identityFailureCode(identity or "prop_registration_locality_invalid")
    end
    if not entry.resetCommandQueued then
        nextReleaseToken = nextReleaseToken + 1
        local token = nextReleaseToken
        entry.resetAttempt = {
            sessionId = record.sessionId, round = record.propsRound, epoch = record.propsEpoch,
            cycle = entry.cycle or 1, vid = entry.vid, object = entry.object, token = token,
        }
        local command = string.format(
            "obj:queueGameEngineLua('beamjoy_avalanche.onPropCycleResetAck(%d, %d, %d, %d, %d)')",
            entry.vid, token, record.propsRound, record.propsEpoch, entry.cycle or 1)
        local moved, code, detail = moveRegisteredProp(entry, entry.padPoint, command)
        if not moved then return false, code, detail end
        entry.resetCommandQueued = true
        entry.resetAckQueuedAtMs = now
        entry.resetStage = "cycle_reset_command_pending"
        return nil, entry.resetStage
    end
    if not entry.resetAck then
        entry.resetStage = "cycle_reset_ack_pending"
        if now - (entry.resetAckQueuedAtMs or now) >= PROP_CYCLE_RESET_ACK_RETRY_MS then
            local attempt = entry.resetAttempt
            if not attempt or attempt.sessionId ~= record.sessionId or attempt.round ~= record.propsRound
                or attempt.epoch ~= record.propsEpoch or attempt.cycle ~= entry.cycle
                or attempt.vid ~= entry.vid or attempt.object ~= object then
                return false, "prop_cycle_reset_ack_identity_invalid"
            end
            local command = string.format(
                "obj:queueGameEngineLua('beamjoy_avalanche.onPropCycleResetAck(%d, %d, %d, %d, %d)')",
                entry.vid, attempt.token, attempt.round, attempt.epoch, attempt.cycle)
            local queued, err = pcall(function() object:queueLuaCommand(command) end)
            if not queued then return false, "prop_transform_ack_command_failed", beamjoy_avalancheDiagnostics.boundedError(err) end
            entry.resetAckQueuedAtMs = now
        end
        return nil, entry.resetStage
    end
    local stable, stableCode = beamjoy_avalanchePropPool.stableOnPad(entry, object, now)
    if stable == false then return false, stableCode end
    if not stable then
        entry.resetStage = stableCode
        return nil, stableCode
    end
    entry.status = "COOLDOWN"
    entry.releaseAtMs = now + math.max(PROP_CYCLE_COOLDOWN_MS, record.releaseIntervalMs or 1000)
    entry.resetCommandQueued, entry.resetAck = false, false
    entry.resetAttempt, entry.resetDeadlineAtMs = nil, nil
    entry.resetStage, entry.resetAckQueuedAtMs = nil, nil
    return true
end

local function getCurrent()
    return current
end

local function updatePropsImpl(state)
    local old = current
    local ready, result, assignedPlan = beamjoy_avalanchePropPool.prepare(old, state, getCurrent)
    if not assignedPlan then return ready, result end
    local expectedPoolSize = #assignedPlan
    if state.phase == "ACTIVE" and not old.propsReleased then
        if #old.props ~= expectedPoolSize then
            beamjoy_avalancheDiagnostics.propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props, phase = state.phase })
            beamjoy_avalanchePropPool.retire(current)
            return false, old.propFailure
        end
        -- ACTIVE may be the first client snapshot after reconnect/restart. The pool starts frozen
        -- but still must pass the same exact-identity/registration gate before release.
        local allConfirmed, pending, pendingReason, pendingVID, pendingSlot, pendingGeneration = true, false, nil, nil, nil, nil
        for _, entry in ipairs(old.props) do
            local object, registry, identity = beamjoy_avalanchePropPool.registeredProp(current, entry)
            if identity == "pending" then
                if entry.releaseToken then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_registration_lost_after_release", {
                        vid = entry.vid, phase = state.phase,
                    })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                pending, allConfirmed = true, false
                pendingReason = pendingReason or "network_registration_pending"
                pendingVID = pendingVID or entry.vid
                pendingSlot, pendingGeneration = pendingSlot or entry.poolIndex, pendingGeneration or entry.slotGeneration
            elseif not object or not registry then
                local code = beamjoy_avalancheDiagnostics.identityFailureCode(identity)
                beamjoy_avalancheDiagnostics.propFailure(old, code, { vid = entry.vid, phase = state.phase })
                beamjoy_avalanchePropPool.retire(current)
                return false, old.propFailure
            elseif not old.propsReady then
                local stable, stableCode = beamjoy_avalanchePropPool.stableOnPad(entry, object, GetCurrentTimeMillis())
                if not stable then
                    if stable ~= false or stableCode == "prop_velocity_unavailable" then
                        pending, allConfirmed = true, false
                        pendingReason = pendingReason or stableCode
                        pendingVID = pendingVID or entry.vid
                        pendingSlot, pendingGeneration = pendingSlot or entry.poolIndex, pendingGeneration or entry.slotGeneration
                    else
                        beamjoy_avalancheDiagnostics.propFailure(old, stableCode, { vid = entry.vid, index = entry.poolIndex, slot = entry.poolIndex,
                            generation = entry.slotGeneration, phase = state.phase })
                        beamjoy_avalanchePropPool.retire(current)
                        return false, old.propFailure
                    end
                end
            end
        end
        if not allConfirmed then
            return false, beamjoy_avalancheDiagnostics.diagnostic("prop_sync_pending", {
                reason = pendingReason or "pool_confirmation_pending",
                vid = pendingVID, index = pendingSlot, slot = pendingSlot, generation = pendingGeneration,
                phase = state.phase,
            })
        end
        old.propsReady = true
        local releasePending, pendingVID, resetPending = false, nil, nil
        local now = GetCurrentTimeMillis()
        old.activeStartedAtMs = old.activeStartedAtMs or now
        local releaseInterval = tonumber(state.releaseInterval) or 1
        if not finiteNumber(releaseInterval) or releaseInterval < 1 or releaseInterval > 30 then
            beamjoy_avalancheDiagnostics.propFailure(old, "prop_release_interval_invalid", { actual = state.releaseInterval })
            beamjoy_avalanchePropPool.retire(current)
            return false, old.propFailure
        end
        for _, entry in ipairs(old.props) do
            if entry.releaseAckRejected then
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_release_ack_identity_invalid", { vid = entry.vid, phase = state.phase })
                beamjoy_avalanchePropPool.retire(current)
                return false, old.propFailure
            end
            if entry.status == "RESETTING" then
                local resetOK, resetCode, detail = progressPropCycleReset(old, entry, now)
                if resetOK == false then
                    local context = resetDiagnostic(entry)
                    context.phase, context.detail = state.phase, detail
                    beamjoy_avalancheDiagnostics.propFailure(old, resetCode, context)
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                releasePending = true
                if not resetPending then
                    resetPending = resetDiagnostic(entry)
                    resetPending.reason = resetCode or resetPending.stage
                end
            elseif entry.status == "HELD" or entry.status == "COOLDOWN" then
                local planItem
                for _, item in ipairs(assignedPlan) do
                    if tonumber(item.index) == tonumber(entry.poolIndex) then planItem = item; break end
                end
                if planItem and tonumber(planItem.releaseAt) and tonumber(state.serverTime) then
                    old.releaseDeadlines = old.releaseDeadlines or {}
                    local releaseAtServer = tonumber(planItem.releaseAt)
                    local serverTime = tonumber(state.serverTime)
                    local deadline = old.releaseDeadlines[entry.poolIndex]
                    if not deadline or deadline.releaseAtServer ~= releaseAtServer then
                        deadline = { releaseAtServer = releaseAtServer, serverTime = serverTime,
                            localAt = now + math.max(0, (releaseAtServer - serverTime) * 1000) }
                        old.releaseDeadlines[entry.poolIndex] = deadline
                    elseif deadline.serverTime ~= serverTime then
                        local snapshotDeadline = now + math.max(0, (releaseAtServer - serverTime) * 1000)
                        deadline.localAt = math.min(deadline.localAt, snapshotDeadline)
                        deadline.serverTime = serverTime
                    end
                end
                local releaseAt = entry.status == "COOLDOWN" and (entry.releaseAtMs or math.huge)
                    or (planItem and old.releaseDeadlines and old.releaseDeadlines[entry.poolIndex]
                    and old.releaseDeadlines[entry.poolIndex].localAt
                    or old.activeStartedAtMs + (math.max(0, (entry.poolIndex or 1) - 1) * releaseInterval * 1000))
                if now < releaseAt then
                    releasePending, pendingVID = true, pendingVID or entry.vid
                    goto continue_release
                end
                local stable, stableCode = beamjoy_avalanchePropPool.stableOnPad(entry, entry.object, now)
                if stable == false or stableCode == "prop_pad_unstable" then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_pad_departed", { vid = entry.vid,
                        index = entry.poolIndex, generation = entry.slotGeneration, phase = state.phase,
                        reason = stableCode })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                if not stable then
                    releasePending, pendingVID = true, pendingVID or entry.vid
                    goto continue_release
                end
                nextReleaseToken = nextReleaseToken + 1
                entry.releaseToken = nextReleaseToken
                entry.releaseAttempt = {
                    sessionId = old.sessionId, round = old.propsRound, epoch = old.propsEpoch,
                    cycle = entry.cycle or 1, vid = entry.vid, object = entry.object,
                }
                local command = string.format(
                    "obj:queueGameEngineLua('beamjoy_avalanche.onPropReleaseAck(%d, %d, %d, %d, %d)')",
                    entry.vid, entry.releaseToken, old.propsRound, old.propsEpoch, entry.cycle or 1)
                local released, releaseCode, detail = moveRegisteredProp(entry, entry.spawnPoint, command)
                if not released then
                    beamjoy_avalancheDiagnostics.propFailure(old, releaseCode, { vid = entry.vid, phase = state.phase, detail = detail })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                entry.releaseQueuedAtMs = now
                entry.status = "RELEASING"
                releasePending, pendingVID = true, pendingVID or entry.vid
            elseif entry.status == "RELEASING" and not entry.releaseAck then
                if now - (entry.releaseQueuedAtMs or now) >= RELEASE_ACK_TIMEOUT_MS then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_release_ack_timeout", { vid = entry.vid, phase = state.phase })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                releasePending, pendingVID = true, pendingVID or entry.vid
            end
            ::continue_release::
        end
        if releasePending then
            local context = resetPending or { reason = "vehicle_engine_release_pending", vid = pendingVID }
            context.phase = state.phase
            return false, beamjoy_avalancheDiagnostics.diagnostic("prop_sync_pending", context)
        end
        old.propsReleased = poolInitiallyReleased(old)
        if old.propsReleased then old.propsHealthCheckAtMs = old.propsHealthCheckAtMs
            or (now + PROP_HEALTH_INTERVAL_MS) end
    elseif state.phase == "ACTIVE" and old.propsReleased then
        local now = GetCurrentTimeMillis()
        if not old.propsHealthCheckAtMs or now >= old.propsHealthCheckAtMs then
            old.propsHealthCheckAtMs = now + PROP_HEALTH_INTERVAL_MS
            if #old.props ~= expectedPoolSize then
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props, phase = state.phase })
                beamjoy_avalanchePropPool.retire(current)
                return false, old.propFailure
            end
            local minZ, maxZ, maxWidth = math.huge, -math.huge, 0
            for _, sample in ipairs(old.route.samples) do
                minZ, maxZ = math.min(minZ, sample.z), math.max(maxZ, sample.z)
                maxWidth = math.max(maxWidth, sample.width or 0)
            end
            for _, entry in ipairs(old.props) do
                if entry.status == "RESETTING" or entry.status == "COOLDOWN" or entry.status == "RELEASING" then
                    goto continue_health
                end
                local object, registry, identity = beamjoy_avalanchePropPool.registeredProp(current, entry)
                if identity == "pending" then
                    return false, beamjoy_avalancheDiagnostics.diagnostic("prop_sync_pending", {
                        reason = "network_registration_pending", vid = entry.vid, index = entry.poolIndex,
                        slot = entry.poolIndex,
                        generation = entry.slotGeneration, phase = state.phase,
                    })
                end
                if not object or not registry or registry.isLocal ~= true
                    or registry.type ~= beamjoy_vehicles.TYPES.PROP or registry.veh ~= entry.object then
                    beamjoy_avalancheDiagnostics.propFailure(old, beamjoy_avalancheDiagnostics.identityFailureCode(identity or "prop_registration_locality_invalid"),
                        { vid = entry.vid, phase = state.phase })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                local ok, pos = false, nil
                if object then ok, pos = pcall(function()
                    local rawPosition = object:getPosition()
                    return rawPosition and vec3(rawPosition) or nil
                end) end
                if not object then
                    beamjoy_avalancheDiagnostics.propFailure(old, beamjoy_avalancheDiagnostics.identityFailureCode(identity), { vid = entry.vid, phase = state.phase })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                if not ok then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_position_query_failed", { vid = entry.vid, phase = state.phase })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                if not pos then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_position_unavailable", { vid = entry.vid, phase = state.phase })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                if not finiteNumber(pos.x) or not finiteNumber(pos.y) or not finiteNumber(pos.z) then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_position_invalid", { vid = entry.vid, phase = state.phase })
                    beamjoy_avalanchePropPool.retire(current)
                    return false, old.propFailure
                end
                local speed = beamjoy_avalanchePlacement.frozenVelocity(object)
                if speed == nil or not finiteNumber(speed) then
                    -- Never infer a stuck prop or reset an out-of-bounds prop without a
                    -- readable physics sample for this exact registered object.
                    entry.stuckSample = nil
                    goto continue_health
                end
                local dx, dy = pos.x - old.route.start.x, pos.y - old.route.start.y
                local progress = dx * old.route.forward.x + dy * old.route.forward.y
                local lateral = math.abs(dx * old.route.forward.y - dy * old.route.forward.x)
                local lateralLimit = math.max(30, maxWidth / 2 + 20)
                local outside = progress < -20 or progress > old.route.length + 20 or lateral > lateralLimit or
                    pos.z < minZ - 50 or pos.z > maxZ + 50
                if outside then
                    entry.stuckSample = nil
                    -- Cycle reset rechecks the exact local VID and confirms freeze, reset
                    -- position, ACK, cooldown, and release through the shared scheduler.
                    -- If any of those checks are unavailable, its existing fail-closed path
                    -- cancels/cleans the round rather than resetting or impulsing another prop.
                    M.requestPropCycleReset(state, entry.vid)
                    goto continue_health
                end
                if speed < PROP_STUCK_SPEED_MPS then
                    local sample = entry.stuckSample
                    if not sample or sample.cycle ~= (entry.cycle or 1)
                        or now < sample.lastAtMs or now - sample.lastAtMs > PROP_HEALTH_INTERVAL_MS * 2 then
                        sample = { cycle = entry.cycle or 1, sinceMs = now }
                        entry.stuckSample = sample
                    end
                    sample.lastAtMs = now
                    sample.position = { x = pos.x, y = pos.y, z = pos.z }
                    if now - sample.sinceMs >= PROP_STUCK_DURATION_MS then
                        M.requestPropCycleReset(state, entry.vid)
                    end
                else
                    entry.stuckSample = nil
                end
                ::continue_health::
            end
        end
    end
    return old.propsReady == true, old.propsReady and nil or beamjoy_avalancheDiagnostics.status("prop_sync_pending")
end

function M.placeForRound(state)
    return beamjoy_avalanchePlacement.placeForRound(state, M.isTrackReady(state) and current.route)
end

function M.onParticipantHoldAck(...)
    return beamjoy_avalanchePlacement.onParticipantHoldAck(...)
end

function M.releaseParticipantHold(state)
    return beamjoy_avalanchePlacement.releaseParticipantHold(state)
end

function M.hasPendingReturn(state)
    return beamjoy_avalanchePlacement.hasPendingReturn(state)
end

function M.abandonReturn()
    return beamjoy_avalanchePlacement.abandonReturn()
end

function M.isReturnVehicleGone()
    return beamjoy_avalanchePlacement.isReturnVehicleGone()
end

function M.returnToSavedPosition(state)
    return beamjoy_avalanchePlacement.returnToSavedPosition(state)
end

function M.crossedFinish()
    return beamjoy_avalanchePlacement.crossedFinish(current and current.ready and current.route)
end

function M.getProgressSnapshot()
    return beamjoy_avalanchePlacement.getProgressSnapshot(current and current.ready and current.route)
end

function M.stop()
    beamjoy_avalancheDiagnostics.reset()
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
    return beamjoy_avalancheDiagnostics.update(state, updatePropsImpl)
end
function M.isPoolReleased(state)
    if not current or type(state) ~= "table" or current.sessionId ~= state.sessionId
        or current.propsRound ~= state.round or current.propsEpoch ~= tonumber(state.epoch)
        or state.phase ~= "ACTIVE" then return false end
    return poolInitiallyReleased(current)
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

-- ==== Prefab loading & track readiness ====
function M.apply(state)
    local id = type(state) == "table" and state.active and state.trackId
    local session = type(state) == "table" and state.sessionId
    if current then
        if not M.isTrackReady(state) then return false, beamjoy_avalancheDiagnostics.status("cleanup_failed") end
        current.round = state.round
        if type(state.propProfiles) == "table" and type(state.propProfiles[state.trackId]) == "table" then
            current.propProfile = state.propProfiles[state.trackId]
        end
        current.propGhostSec = tonumber(state.propGhostSec) or 3
        return true
    end
    local offsetX = state.offsetX
    if offsetX ~= 0 and offsetX ~= 2600 then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
    if type(id) ~= "string" or #id < 1 or #id > 64 or id:find("..", 1, true)
        or id:find("/", 1, true) or id:find("\\", 1, true) or not id:match("^[A-Za-z0-9 _%-]+$") then
        return false, beamjoy_avalancheDiagnostics.status("invalid_track_id")
    end
    local trackName = "beamjoy-avalanche-" .. tostring(session)
    local art = "art/" .. id
    local mapOk, map = pcall(function() return getCurrentLevelIdentifier and getCurrentLevelIdentifier() end)
    if not mapOk or type(map) ~= "string" or map == "" then return false, beamjoy_avalancheDiagnostics.status("map_unavailable") end
    if type(state.map) ~= "string" or state.map == "" then return false, beamjoy_avalancheDiagnostics.status("map_unavailable") end
    if state.map ~= map then return false, beamjoy_avalancheDiagnostics.status("wrong_map") end
    local ok, trackData = pcall(jsonReadFile, art .. ".json")
    if not ok or not trackData then return false, beamjoy_avalancheDiagnostics.status("content_unavailable") end
    if not beamjoy_avalanchePlacement.buildLinearRoute(trackData) then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
    if offsetX ~= 0 then
        local layout = trackData.beamjoyLayout
        if type(layout) ~= "table" or type(layout.spawns) ~= "table" or type(layout.finish) ~= "table"
            or not finiteNumber(layout.finish.x) then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
        for _, spawn in ipairs(layout.spawns) do
            if type(spawn) ~= "table" or not finiteNumber(spawn.x) then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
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
        return false, beamjoy_avalancheDiagnostics.status("builder_unavailable")
    end
    local profile = type(state.propProfiles) == "table" and state.propProfiles[id] or nil
    local record = { trackId = id, sessionId = session, trackName = trackName, builder = builder,
        offsetX = offsetX, round = state.round, epoch = state.epoch,
        propsEpoch = tonumber(state.epoch) or tonumber(state.round) or 0, propProfile = profile,
        propGhostSec = tonumber(state.propGhostSec) or 3 }
    current = record
    local loaded, result = pcall(builder.load, trackData, true, nil, nil, true, false)
    if not loaded or result == false then return false, beamjoy_avalancheDiagnostics.status("track_load_failed") end
    local measured, route = pcall(beamjoy_avalanchePlacement.routeFromBuilder, builder)
    record.route = measured and route or nil
    if not record.route then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
    if not beamjoy_avalanchePlacement.applyLayout(record.route, trackData.beamjoyLayout) then
        return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry")
    end
    record.prefabSpawned = true
    local spawned, result = pcall(spawnPrefab, trackName, art .. ".prefab.json",
        tostring(offsetX) .. " 0 0", "0 0 1", "1 1 1")
    if not spawned or result == nil or result == false then return false, beamjoy_avalancheDiagnostics.status("prefab_spawn_failed") end
    if offsetX ~= 0 then
        local checked, correct = pcall(beamjoy_avalanchePlacement.prefabTriggersMatch, id, offsetX)
        if not checked or not correct then return false, beamjoy_avalancheDiagnostics.status("prefab_spawn_failed") end
    end
    local padSpec, padErr = beamjoy_avalanchePlacement.choosePadSpec(record.route, offsetX, id)
    if not padSpec then return false, beamjoy_avalancheDiagnostics.status(padErr or "pad_candidate_unavailable") end
    local padMesh, meshErr = beamjoy_avalanchePlacement.createPadMesh(padSpec)
    if not padMesh then return false, beamjoy_avalancheDiagnostics.status(meshErr or "pad_candidate_unavailable") end
    record.padSpec = padSpec
    record.padMesh = padMesh
    record.ready = true
    return true
end
return M
