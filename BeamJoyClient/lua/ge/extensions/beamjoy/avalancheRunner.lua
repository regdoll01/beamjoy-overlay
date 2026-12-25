local M = { dependencies = {
    "beamjoy_avalancheDiagnostics",
    "beamjoy_avalanchePlacement",
    "beamjoy_avalanchePropGhost",
} }
local current

-- ==== Constants & mutable runtime state ====
-- Adapted from BeamJoy footballRunner's network-PROP lifecycle (BeamMP wraps
-- core_vehicles.spawnNewVehicle). Avalanche reset semantics originate in
-- https://github.com/SaltySnail/BeamMP-Avalanche/tree/b9b61ec2f624ae19a9d7e4eac651bdd0b701c1ed
-- (Client/lua/ge/extensions/Avalanche.lua: reset whitelist + recovery.loadHome trigger).
-- Upstream contains no automatic prop spawn scheduler; this bounded pool is the approved adaptation.
local DEFAULT_PROP_POOL_SIZE_MAX = 12 -- before the first server snapshot
local PROP_DELETE_TIMEOUT_MS, PROP_DELETE_POLL_MS = 5000, 100
local PROP_HEALTH_INTERVAL_MS = 500
local PROP_STUCK_SPEED_MPS, PROP_STUCK_DURATION_MS = 0.3, 8000
local PROP_COLLISION_WAIT_MS, PROP_COLLISION_POLL_MS = 1500, 75
local cleanupProps, pollRetiredProps
local nextReleaseToken = 0
local RELEASE_ACK_TIMEOUT_MS = 3000
local PROP_CYCLE_RESET_TIMEOUT_MS = 5000
local PROP_CYCLE_RESET_ACK_RETRY_MS = 250
local PROP_CYCLE_COOLDOWN_MS = 1500
local PAD_STABLE_MS, PAD_POSITION_TOLERANCE, PAD_SPEED_TOLERANCE = 500, 0.35, 0.05
local PAD_SURFACE_BELOW_TOLERANCE, PAD_SURFACE_ABOVE_TOLERANCE = 0.25, 0.35

local function finiteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end
local function boundedReleaseSpeed(value)
    return finiteNumber(value) and value > 0 and value <= 100 and value or nil
end
local function usableVehicleID(value)
    return finiteNumber(value) and value >= 0 and value % 1 == 0
end

-- ==== Prop identity, registry safety & cleanup ====
local function registryServerKey(registry, expectedOwnerID)
    if type(registry) ~= "table" or expectedOwnerID == nil then return nil end
    if registry.ownerID ~= nil and tonumber(registry.ownerID) ~= tonumber(expectedOwnerID) then return nil end
    local serverVID = tostring(registry.serverVID or "")
    if serverVID:find("-", 1, true) then
        local prefix = tostring(expectedOwnerID) .. "-"
        if serverVID:sub(1, #prefix) ~= prefix then return nil end
        local suffix = serverVID:sub(#prefix + 1)
        if not suffix:match("^%d+$") or not usableVehicleID(tonumber(suffix)) then return nil end
        return serverVID
    end
    if registry.ownerID == nil or tonumber(registry.ownerID) ~= tonumber(expectedOwnerID)
        or not usableVehicleID(tonumber(registry.serverVID)) then return nil end
    return tostring(registry.ownerID) .. "-" .. tostring(tonumber(registry.serverVID))
end
local function cleanup()
    beamjoy_avalancheDiagnostics.clearPendingSince()
    local old = current
    if not old then return true end
    old.ready = false
    if cleanupProps then cleanupProps() end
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
    local propsRemoved = pollRetiredProps(old)
    if failed or not propsRemoved then return false end
    current = nil
    return true
end

local function propEntryAlive(entry)
    if not entry or not usableVehicleID(entry.vid) then return nil, nil, "prop_object_identity_invalid" end
    local ok, object = pcall(function() return be:getObjectByID(entry.vid) end)
    if not ok then return nil, nil, "prop_object_lookup_failed" end
    if not object then return nil, nil, "prop_object_missing" end
    if object ~= entry.object then return nil, nil, "prop_object_replaced" end
    if object.jbeam ~= entry.model then return nil, nil, "prop_model_changed" end
    local registryOk, registry = pcall(function()
        return beamjoy_vehicles and beamjoy_vehicles.getVehicle(entry.vid, true)
    end)
    if not registryOk then return nil, nil, "prop_registry_lookup_failed" end
    if registry and registry.isLocal == false then return nil, nil, "prop_registry_not_local" end
    if registry and registry.type and registry.type ~= beamjoy_vehicles.TYPES.PROP then
        return nil, nil, "prop_registry_wrong_type"
    end
    return object, registry
end

local function registeredProp(entry)
    local object, registry, failure = propEntryAlive(entry)
    if not object then return nil, nil, failure end
    -- A locally registered object is usable only for the session/round/epoch
    -- that created its pool entry; GE IDs alone can be reused after teardown.
    if not current or entry.sessionId ~= current.sessionId
        or entry.round ~= current.propsRound or entry.epoch ~= current.propsEpoch
        or entry.trackId ~= current.trackId or entry.arenaOffsetX ~= current.offsetX
        or entry.ownerID ~= current.localPropOwnerID then
        return nil, nil, "prop_pool_generation_changed"
    end
    if not registry then
        if entry.registered then return nil, nil, "prop_registration_lost" end
        return object, nil, "pending"
    end
    if registry.isLocal ~= true then return nil, nil, "prop_registration_locality_invalid" end
    if registry.type ~= beamjoy_vehicles.TYPES.PROP then return nil, nil, "prop_registration_type_invalid" end
    if registry.veh ~= object then return nil, nil, "prop_registration_object_mismatch" end
    if registry.ownerID ~= nil and tonumber(registry.ownerID) ~= tonumber(entry.ownerID) then
        return nil, nil, entry.registered and "prop_registration_lost" or "prop_registration_owner_mismatch"
    end
    if registry.vid ~= nil and tonumber(registry.vid) ~= tonumber(entry.vid) then
        return nil, nil, entry.registered and "prop_registration_lost" or "prop_registration_identity_mismatch"
    end
    if (entry.planSessionId ~= nil and entry.networkVID == nil) or registry.serverVID == nil then
        if entry.registered then return nil, nil, "prop_registration_lost" end
        return object, registry, "pending"
    end
    if not usableVehicleID(tonumber(registry.remoteVID)) then
        return nil, nil, entry.registered and "prop_registration_lost" or "prop_registration_identity_mismatch"
    end
    local serverKey = registryServerKey(registry, entry.ownerID)
    local expectedServerVID = entry.networkVID ~= nil
        and (tostring(entry.ownerID) .. "-" .. tostring(entry.networkVID)) or nil
    if not serverKey or (entry.planSessionId ~= nil and serverKey ~= expectedServerVID) then
        if entry.registered then return nil, nil, "prop_registration_lost" end
        return nil, nil, "prop_registration_identity_mismatch"
    end
    if not entry.registered then
        entry.registered = true
        beamjoy_avalanchePropGhost.clearPropGhostProtection(entry.vid)
        beamjoy_avalanchePropGhost.startAvalanchePropGhost(entry, current and current.propGhostSec or 3)
    end
    return object, registry
end

local function propPosition(object)
    local ok, position = pcall(function()
        local raw = object:getPosition()
        return raw and vec3(raw) or nil
    end)
    if not ok then return nil, "prop_position_query_failed" end
    if not position or not finiteNumber(position.x) or not finiteNumber(position.y)
        or not finiteNumber(position.z) then return nil, "prop_position_invalid" end
    return position
end

local function boundedPadSpeedTolerance(value)
    if not finiteNumber(value) then return PAD_SPEED_TOLERANCE end
    return math.max(PAD_SPEED_TOLERANCE, math.min(value, 0.2))
end

local function boundedPadLandingOffset(value)
    if not finiteNumber(value) then return nil end
    return math.max(0, math.min(value, 0.25))
end

local function poolSizeMax(state)
    if not state or state.poolSizeMax == nil then return DEFAULT_PROP_POOL_SIZE_MAX end
    local value = tonumber(state.poolSizeMax)
    if finiteNumber(value) and value >= 1 and value % 1 == 0 then return value end
    return nil
end

local function isPreparationPhase(state)
    return state.phase == "PREPARING" or state.phase == "COUNTDOWN"
end

local function isPoolPhase(state)
    return state.active == true and (isPreparationPhase(state) or state.phase == "ACTIVE")
end

local function findCatalogEntry(state, model, config, enabledOnly)
    for _, entry in ipairs(type(state.propCatalog) == "table" and state.propCatalog or {}) do
        if type(entry) == "table" and entry.model == model
            and ((config == nil and enabledOnly == true) or entry.config == config)
            and (not enabledOnly or entry.enabled == true) then return entry end
    end
end

local function isCatalogModel(state, model)
    return findCatalogEntry(state, model, nil, true) ~= nil
end

local function stableOnPad(entry, object, now)
    local position, positionError = propPosition(object)
    if not position then return false, positionError end
    local pad = entry.padPoint
    if not pad then return false, "prop_pad_missing" end
    local dx, dy = position.x - pad.x, position.y - pad.y
    local speed = beamjoy_avalanchePlacement.frozenVelocity(object)
    if speed == nil or not finiteNumber(speed) then return false, "prop_velocity_unavailable" end
    local surfaceZ = pad.surfaceZ or pad.z
    local referenceZ = surfaceZ + (entry.padReferenceHeight or 0)
    local outsideHeight = pad.surfaceZ ~= nil
        and (position.z < referenceZ - PAD_SURFACE_BELOW_TOLERANCE
            or position.z > referenceZ + PAD_SURFACE_ABOVE_TOLERANCE)
        or pad.surfaceZ == nil and math.abs(position.z - pad.z) > PAD_POSITION_TOLERANCE
    if dx * dx + dy * dy > PAD_POSITION_TOLERANCE ^ 2
        or speed > (entry.padSpeedTolerance or PAD_SPEED_TOLERANCE) or outsideHeight then
        entry.padStableSinceMs, entry.lastPadSampleMs = nil, nil
        return nil, "prop_pad_unstable"
    end
    if entry.lastPadSampleMs and (now < entry.lastPadSampleMs
        or now - entry.lastPadSampleMs > PAD_STABLE_MS * 2) then
        entry.padStableSinceMs = nil
    end
    entry.padStableSinceMs = entry.padStableSinceMs or now
    entry.lastPadSampleMs = now
    if now - entry.padStableSinceMs < PAD_STABLE_MS then return nil, "prop_pad_control_pending" end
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
    local position = entry.object and propPosition(entry.object)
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

-- ==== Spawn authorization & pool reconciliation ====
-- Reconcile the authoritative local slice of the server plan with exact owned
-- objects. This is the gate shared by preparation, release, reset and health
-- processing; a GE VID or a matching count alone never satisfies a slot.
local function reconcileOwnedPool(record, plan, ownerID, allowTopUp)
    local function serverVacancy(slot)
        -- Legacy snapshots predate per-slot registration state. Keep their initial
        -- pool behavior, but a modern plan must explicitly publish vacancy.
        if slot.sessionId == nil and slot.generation == nil and slot.status == nil
            and slot.networkVID == nil then return true end
        return slot.networkVID == nil and slot.status == "PLANNED"
            and tonumber(slot.generation) ~= nil
    end
    local function waitForVacancy(slot, entry)
        return false, "prop_replacement_wait", {
            vid = entry and entry.vid or slot.networkVID,
            index = slot.index,
            slot = slot.index,
            generation = tonumber(slot.generation),
            reason = "server_vacancy_not_confirmed",
        }
    end
    local byIndex = {}
    for _, entry in ipairs(record.props or {}) do
        if not entry.poolIndex or byIndex[entry.poolIndex] then
            return false, "prop_pool_entry_duplicate"
        end
        byIndex[entry.poolIndex] = entry
    end
    local desired = {}
    for _, slot in ipairs(plan or {}) do desired[tonumber(slot.index)] = true end
    for index in pairs(byIndex) do
        if not desired[index] then return false, "prop_pool_entry_unplanned" end
    end
    local missing, retained = {}, {}
    for _, slot in ipairs(plan or {}) do
        local index = tonumber(slot.index)
        local entry = index and byIndex[index]
        if not entry then
            if not serverVacancy(slot) then return waitForVacancy(slot) end
            missing[#missing + 1] = slot
        elseif entry.slotGeneration ~= tonumber(slot.generation)
            and entry.sessionId == record.sessionId and entry.round == record.propsRound
            and entry.epoch == record.propsEpoch and entry.ownerID == ownerID
            and entry.trackId == record.trackId and entry.arenaOffsetX == record.offsetX
            and entry.planSessionId == slot.sessionId and tonumber(entry.planRound) == tonumber(slot.round)
            and tonumber(entry.planEpoch) == tonumber(slot.planEpoch)
            and entry.model == slot.model and entry.config == slot.config
            and allowTopUp and tonumber(slot.generation) > tonumber(entry.slotGeneration or 0) then
            if not serverVacancy(slot) then return waitForVacancy(slot, entry) end
            local lookupOk, liveObject = pcall(function() return be:getObjectByID(entry.vid) end)
            if not lookupOk then return waitForVacancy(slot, entry) end
            if liveObject ~= nil then return waitForVacancy(slot, entry) end
            local registryOk, registry = pcall(function()
                return beamjoy_vehicles and beamjoy_vehicles.getVehicle(entry.vid, true)
            end)
            if not registryOk or registry or entry.registered ~= true then
                return waitForVacancy(slot, entry)
            end
            missing[#missing + 1] = slot
        elseif entry.sessionId ~= record.sessionId or entry.round ~= record.propsRound
            or entry.epoch ~= record.propsEpoch or entry.ownerID ~= ownerID
            or entry.trackId ~= record.trackId or entry.arenaOffsetX ~= record.offsetX
            or entry.slotGeneration ~= tonumber(slot.generation)
            or entry.planSessionId ~= slot.sessionId or tonumber(entry.planRound) ~= tonumber(slot.round)
            or tonumber(entry.planEpoch) ~= tonumber(slot.planEpoch)
            or entry.model ~= slot.model or entry.config ~= slot.config then
            return false, "prop_pool_entry_mismatch"
        else
            if slot.networkVID ~= nil then
                local networkVID = tonumber(slot.networkVID)
                if not usableVehicleID(networkVID) then return false, "prop_pool_entry_mismatch" end
                for _, other in ipairs(record.props or {}) do
                    if other ~= entry and tonumber(other.networkVID) == networkVID then
                        return false, "prop_pool_entry_mismatch"
                    end
                end
                if entry.networkVID ~= nil and tonumber(entry.networkVID) ~= networkVID then
                    return false, "prop_pool_entry_mismatch"
                end
                entry.networkVID = networkVID
            end
            local ok, liveObject = pcall(function() return be:getObjectByID(entry.vid) end)
            if not ok then
                -- Leave engine lookup failures to the phase validator so its
                -- beamjoy_avalancheDiagnostics.diagnostic retains the exact VID and phase context.
                retained[#retained + 1] = entry
            elseif liveObject and liveObject ~= entry.object then
                -- Let the phase validator report substitution with its original
                -- identity beamjoy_avalancheDiagnostics.diagnostic; never treat a reused VID as a vacant slot.
                retained[#retained + 1] = entry
            elseif not liveObject then
                if not allowTopUp then
                    return false, "prop_object_missing", entry
                end
                -- Local disappearance is not server confirmation. Keep the exact
                -- record until a newer PLANNED/nil-VID slot generation arrives.
                return waitForVacancy(slot, entry)
            else
                retained[#retained + 1] = entry
            end
        end
    end
    if #missing > 0 and not allowTopUp then return false, "prop_pool_incomplete" end
    record.props = retained
    return true, nil, missing
end

-- ==== Transform, release impulse & cycle reset ====
local function propDirection(record)
    local heading = record.propProfile and record.propProfile.heading
    local x, y
    if type(heading) == "table" and finiteNumber(heading.x) and finiteNumber(heading.y)
        and heading.x * heading.x + heading.y * heading.y > 0 then
        x, y = heading.x, heading.y
    else
        x, y = -record.route.forward.x, -record.route.forward.y
    end
    local direction = vec3(x, y, 0)
    if not finiteNumber(x) or not finiteNumber(y) or x * x + y * y == 0 then
        direction = vec3(0, -1, 0)
    end
    return direction:normalized()
end

local function moveRegisteredProp(entry, destination, callback)
    local object, registry, identity = registeredProp(entry)
    if not object then return false, beamjoy_avalancheDiagnostics.identityFailureCode(identity) end
    if not registry then return false, "prop_sync_pending" end
    if not destination or not finiteNumber(destination.x) or not finiteNumber(destination.y)
        or not finiteNumber(destination.z) then return false, "prop_transform_invalid" end
    local ok, result = pcall(function()
        local direction = propDirection(current)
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
    local object, registry, identity = registeredProp(entry)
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
            local object, registry, identity = registeredProp(entry)
            if object ~= entry.object or not registry or identity == "pending" then
                entry.releaseAckRejected = true
                return false
            end
            -- An accepted duplicate may arrive after physics has moved the prop.
            if entry.releaseAck == true then return true end
            local position = propPosition(object)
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
                cleanupProps()
                return false
            end
            entry.releaseAck = true
            local profile = record.propProfile
            local impulseApplied, impulseCode, impulseDetail = applyPropReleaseImpulse(record, entry, profile)
            if not impulseApplied then
                beamjoy_avalancheDiagnostics.propFailure(record, impulseCode, { vid = entry.vid, phase = "ACTIVE", cycle = entry.cycle,
                    detail = impulseDetail })
                cleanupProps()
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
            local object, registry, identity = registeredProp(entry)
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
            local object, registry, identity = registeredProp(entry)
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
    local object, registry, identity = registeredProp(entry)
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
    local stable, stableCode = stableOnPad(entry, object, now)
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

-- Keep retired entries until the engine removes the exact objects. A late
-- spawn echo must not outlive teardown or allow a new round to reuse the pool.
local function deleteExactProp(entry)
    if not entry or not entry.object then return false end
    if usableVehicleID(entry.vid) then
        local lookupOk, live = pcall(function() return be:getObjectByID(entry.vid) end)
        if not lookupOk then return false end
        if live ~= entry.object then return true end -- old object is already gone; never delete a VID replacement
    end
    local deleteOk, result = pcall(function() return entry.object:delete() end)
    if not deleteOk or result == false then
        beamjoy_avalancheDiagnostics.cleanupError("delete exact prop", deleteOk and "returned false" or result)
        return false
    end
    if not usableVehicleID(entry.vid) then return true end
    local verifyOk, remaining = pcall(function() return be:getObjectByID(entry.vid) end)
    return verifyOk and remaining ~= entry.object
end

pollRetiredProps = function(record)
    if not record.retiredProps then return true end
    local now = GetCurrentTimeMillis()
    for entry, deadline in pairs(record.retiredProps) do
        if not usableVehicleID(entry.vid) then
            if now >= (entry.nextDeleteAt or 0) then
                entry.nextDeleteAt = now + PROP_DELETE_POLL_MS
                local idOk, recoveredVID = pcall(function() return entry.object:getID() end)
                if idOk and usableVehicleID(recoveredVID) then
                    entry.vid = recoveredVID
                    local checked, live = pcall(function() return be:getObjectByID(recoveredVID) end)
                    if checked and live ~= entry.object then
                        record.retiredProps[entry] = nil
                    elseif checked then
                        if deleteExactProp(entry) then record.retiredProps[entry] = nil end
                    end
                else
                    if deleteExactProp(entry) then record.retiredProps[entry] = nil end
                end
            end
        else
            local checked, object = pcall(function() return be:getObjectByID(entry.vid) end)
            if checked and object ~= entry.object then
                record.retiredProps[entry] = nil
            elseif checked and now >= (entry.nextDeleteAt or 0) then
                local ownedObject, registry = propEntryAlive(entry)
                -- The registry may be the exact validation failure that caused teardown. The object
                -- reference plus the native ID lookup still proves this is the object this batch spawned.
                if not ownedObject and object == entry.object then ownedObject = entry.object end
                if ownedObject and (registry and registry.serverVID or now >= deadline) then
                    entry.nextDeleteAt = now + PROP_DELETE_POLL_MS
                    if ownedObject == entry.object and deleteExactProp(entry) then record.retiredProps[entry] = nil end
                end
            end
        end
    end
    return next(record.retiredProps) == nil
end

cleanupProps = function()
    local old = current
    if not old or not old.props or #old.props == 0 then return end
    old.retiredProps = old.retiredProps or {}
    local deadline = GetCurrentTimeMillis() + PROP_DELETE_TIMEOUT_MS
    for _, entry in ipairs(old.props) do
        beamjoy_avalanchePropGhost.stopAvalanchePropGhost(entry)
        old.retiredProps[entry] = deadline
    end
    old.props = {}
    old.propsReady = false
    old.propsReleased = false
    old.reservedPads = nil
    old.padWaitStartedAt = nil
end

-- ==== Spawn authorization ====
local function spawnProp(model, opt)
    if current then current.spawningModel, current.spawningConfig = model, opt.config end
    local vehicles = beamjoy_vehicles
    local previousHandler = vehicles and vehicles.onBJRequestCanSpawnVehicle
    local authExtensions = extensions
    local previousHook = authExtensions and authExtensions.hook
    local authorizationDenied = false
    if vehicles then
        vehicles.onBJRequestCanSpawnVehicle = function(req, requestedModel, config, action)
            if current and current.spawningProps and requestedModel == current.spawningModel
                and config == current.spawningConfig then
                req.state = true
                return
            end
            if previousHandler then return previousHandler(req, requestedModel, config, action) end
        end
    end
    if type(previousHook) == "function" then
        authExtensions.hook = function(name, request, requestedModel, requestedConfig, action, ...)
            local result = previousHook(name, request, requestedModel, requestedConfig, action, ...)
            if name == "onBJRequestCanSpawnVehicle" and current and requestedModel == current.spawningModel
                and requestedConfig == current.spawningConfig and action == "spawn"
                and type(request) == "table" and request.state == false then
                authorizationDenied = true
            end
            return result
        end
    end
    local ok, object = pcall(core_vehicles.spawnNewVehicle, model, opt)
    local function restoreAuthHook()
        if vehicles then vehicles.onBJRequestCanSpawnVehicle = previousHandler end
        if authExtensions and authExtensions.hook ~= previousHook then authExtensions.hook = previousHook end
        if current then current.spawningModel, current.spawningConfig = nil, nil end
    end
    local function discardDeniedObject(deniedObject)
        local idOk, vid = pcall(function() return deniedObject:getID() end)
        if current then
            current.props = current.props or {}
            current.props[#current.props + 1] = {
                vid = idOk and vid or nil, object = deniedObject, model = model,
            }
        end
        local deleted, result = pcall(function() return deniedObject:delete() end)
        if not deleted or result == false then
            beamjoy_avalancheDiagnostics.cleanupError("delete spawn denied by authorization hook", deleted and "returned false" or result)
        end
    end
    if not ok then
        restoreAuthHook()
        return nil, "prop_spawn_exception", beamjoy_avalancheDiagnostics.boundedError(object)
    end
    if authorizationDenied then
        if object then discardDeniedObject(object) end
        restoreAuthHook()
        return nil, "prop_spawn_rejected", "vehicle authorization hook denied request"
    end
    if object then
        restoreAuthHook()
        return object
    end
    -- A nil result is ambiguous until the full extension hook chain confirms it was not an
    -- explicit denial. Never turn a hook veto into a system-owned spawn retry.
    local selector = extensions and extensions.vehicleSelector
    local baseSpawn = selector and selector.baseFunctions and selector.baseFunctions.core_vehicles
        and selector.baseFunctions.core_vehicles.spawnNewVehicle
    if baseSpawn then
        local baseOk, baseObject = pcall(baseSpawn, model, opt)
        if authorizationDenied then
            if baseOk and baseObject then discardDeniedObject(baseObject) end
            restoreAuthHook()
            return nil, "prop_spawn_rejected", "vehicle authorization hook denied request"
        end
        restoreAuthHook()
        if baseOk and baseObject then return baseObject end
    else
        restoreAuthHook()
    end
    return nil, "prop_spawn_rejected", beamjoy_avalancheDiagnostics.boundedError(object)
end

function M.isSpawningProp(model, config)
    return current ~= nil and current.spawningProps == true
        and model == current.spawningModel and config == current.spawningConfig
end

function M.isOwnedProp(vid, model)
    if not current then return false end
    if current.spawningProps == true and (model == nil or current.spawningModel == model) then
        return true
    end
    local numericVid = tonumber(vid)
    for _, entry in ipairs(current.props or {}) do
        if entry.vid == numericVid then return true end
    end
    return false
end

local function ownPlayerID(state)
    local ok, nickname = pcall(function() return MPConfig.getNickname() end)
    if not ok or type(nickname) ~= "string" then return nil end
    for _, participant in ipairs(state.participants or {}) do
        if participant.playerName == nickname then return tonumber(participant.playerID) end
    end
end

-- ==== Arena bounds, route spline, reset triggers & reserve pads ====
-- ==== Pool runtime update loop ====
local function updatePropsImpl(state)
    local old = current
    if not old then return false, beamjoy_avalancheDiagnostics.status("track_unavailable") end
    pollRetiredProps(old)
    if type(state) ~= "table" or not old.ready or state.sessionId ~= old.sessionId or
        state.trackId ~= old.trackId then
        if old.props and #old.props > 0 then cleanupProps() end
        return false, beamjoy_avalancheDiagnostics.status("track_unavailable")
    end
    if type(state.propProfiles) == "table" and type(state.propProfiles[state.trackId]) == "table" then
        old.propProfile = state.propProfiles[state.trackId]
    end
    old.propGhostSec = tonumber(state.propGhostSec) or 3
    local ownerValue = state.propOwnerID
    if ownerValue == nil then ownerValue = state.hostID end -- compatibility with pre-pool snapshots
    local ownerID, localID = tonumber(ownerValue), ownPlayerID(state)
    local plan = type(state.poolPlan) == "table" and state.poolPlan or nil
    local maxPoolSize = poolSizeMax(state)
    local assignedPlan = {}
    local planInvalid = false
    if plan then
        local allowed, seen, members = {}, {}, {}
        for _, entry in ipairs(type(state.propCatalog) == "table" and state.propCatalog or {}) do
            if type(entry) == "table" and entry.enabled == true then
                allowed[tostring(entry.model) .. "/" .. tostring(entry.config)] = true
            end
        end
        for _, participant in ipairs(type(state.participants) == "table" and state.participants or {}) do
            members[tonumber(participant.playerID)] = true
        end
        local declared = tonumber(state.poolSize or state.propPoolSize)
        local planReason
        local activePoolPhase = isPoolPhase(state)
        if #plan == 0 and not activePoolPhase then
            old.poolPlanDiagnostic = nil
        elseif activePoolPhase and (not maxPoolSize or not finiteNumber(declared)
            or declared < 1 or declared > maxPoolSize) then
            planInvalid, planReason = true, "declared_size_invalid"
        elseif activePoolPhase and #plan ~= declared then
            planInvalid, planReason = true, "declared_size_mismatch"
        end
        for _, item in ipairs(plan) do
            local index = type(item) == "table" and tonumber(item.index) or nil
            local reason
            if type(item) ~= "table" then
                reason = "entry_invalid"
            elseif not maxPoolSize or not index or index < 1 or index > maxPoolSize or index % 1 ~= 0 then
                reason = "index_invalid"
            elseif seen[index] then
                reason = "index_duplicate"
            elseif not members[tonumber(item.ownerID)] then
                reason = "owner_not_participant"
            elseif not allowed[tostring(item.model) .. "/" .. tostring(item.config)] then
                reason = "model_config_not_allowed"
            elseif state.poolGeneration ~= nil and (not usableVehicleID(tonumber(item.generation))
                or tonumber(item.generation) < 1 or item.sessionId ~= state.sessionId
                or tonumber(item.round) ~= tonumber(state.round)
                or tonumber(item.planEpoch) ~= tonumber(state.epoch)) then
                reason = "slot_generation_invalid"
            end
            if reason then
                planInvalid = true
                planReason = planReason or reason
            else
                seen[index] = true
            end
            if type(item) == "table" and tonumber(item.ownerID) == localID
                and type(item.model) == "string" and type(item.config) == "string" then
                assignedPlan[#assignedPlan + 1] = item
            end
        end
        if planInvalid then
            local function safeValue(value)
                local kind = type(value)
                if kind ~= "string" and kind ~= "number" and kind ~= "boolean" then return "<" .. kind .. ">" end
                return tostring(value):gsub("[%c;|,]", "_"):sub(1, 48)
            end
            local entries = {}
            for i = 1, maxPoolSize or DEFAULT_PROP_POOL_SIZE_MAX do
                local item = plan[i]
                if item == nil then
                    entries[#entries + 1] = tostring(i) .. "=<missing>"
                elseif type(item) ~= "table" then
                    entries[#entries + 1] = tostring(i) .. "=<" .. type(item) .. ">"
                else
                    entries[#entries + 1] = table.concat({ tostring(i), "idx=" .. safeValue(item.index),
                        "owner=" .. safeValue(item.ownerID), "model=" .. safeValue(item.model),
                        "config=" .. safeValue(item.config) }, ",")
                end
            end
            local participants, catalog = {}, {}
            for _, participant in ipairs(type(state.participants) == "table" and state.participants or {}) do
                participants[#participants + 1] = safeValue(participant.playerID)
            end
            for _, entry in ipairs(type(state.propCatalog) == "table" and state.propCatalog or {}) do
                if type(entry) == "table" and entry.enabled == true then
                    catalog[#catalog + 1] = safeValue(entry.model) .. "/" .. safeValue(entry.config)
                end
            end
            old.poolPlanDiagnostic = {
                reason = planReason or "plan_invalid",
                declared = safeValue(declared), poolSize = safeValue(state.poolSize),
                propPoolSize = safeValue(state.propPoolSize), planCount = safeValue(#plan),
                poolPlanSummary = table.concat(entries, ";"),
                participantIDs = table.concat(participants, ","),
                enabledModelConfigs = table.concat(catalog, ","),
            }
        else
            old.poolPlanDiagnostic = nil
        end
    elseif isPoolPhase(state) then
        planInvalid = true
        old.poolPlanDiagnostic = { reason = "pool_plan_missing" }
    end
    local isOwner = localID ~= nil and #assignedPlan > 0
    if planInvalid then
        beamjoy_avalancheDiagnostics.propFailure(old, "prop_pool_plan_invalid", old.poolPlanDiagnostic)
        cleanupProps()
        return false, old.propFailure
    end
    if not state.active or not isOwner or (state.phase ~= "PREPARING" and state.phase ~= "COUNTDOWN"
        and state.phase ~= "ACTIVE") then
        if old.props and #old.props > 0 then cleanupProps() end
        old.propOwner = isOwner
        return true
    end
    if old.propOwner ~= true then
        cleanupProps()
        old.propOwner = true
    end
    old.localPropOwnerID = localID
    if old.collisionWaitSessionId ~= state.sessionId then
        old.collisionWaitSessionId = state.sessionId
        old.collisionWaitStartedAt, old.collisionNextPollAt = nil, nil
    end
    old.props = old.props or {}
    if old.propsRound ~= state.round then
        if old.props and #old.props > 0 then cleanupProps() end
        old.propsRound, old.propsFailed, old.propFailure = state.round, false, nil
        old.activeStartedAtMs = nil
        old.releaseDeadlines = nil
        old.reservedPads, old.padWaitStartedAt = nil, nil
        old.collisionWaitStartedAt, old.collisionNextPollAt = nil, nil
    end
    old.propsEpoch = tonumber(state.epoch) or tonumber(state.round) or 0
    old.poolGeneration = state.poolGeneration
    old.assignedPlan = assignedPlan
    local expectedPoolSize = #assignedPlan
    if old.propsFailed then return false, old.propFailure or beamjoy_avalancheDiagnostics.status("prop_pool_failed") end
    if not pollRetiredProps(old) then
        return false, beamjoy_avalancheDiagnostics.diagnostic("prop_sync_pending", { reason = "retired_prop_cleanup_pending" })
    end
    local declaredPoolSize = tonumber(state.propPoolSize)
    if not finiteNumber(declaredPoolSize) or declaredPoolSize < 1 or declaredPoolSize > maxPoolSize
        or expectedPoolSize < 1 then
        beamjoy_avalancheDiagnostics.propFailure(old, "prop_pool_size_invalid", { expected = maxPoolSize, actual = declaredPoolSize })
        cleanupProps()
        return false, old.propFailure
    end
    -- Once the first object exists, any missing slot is a lost pool identity.
    -- The approved pool has no replacement spawn or ownership handoff.
    local canTopUp = #old.props == 0
        and isPreparationPhase(state)
    local planReconciled, planError, missingSlots = reconcileOwnedPool(old, assignedPlan, localID, canTopUp)
    if not planReconciled then
        if planError == "prop_replacement_wait" then
            return false, beamjoy_avalancheDiagnostics.diagnostic("prop_sync_pending", { reason = "replacement_object_removal_pending",
                vid = type(missingSlots) == "table" and missingSlots.vid or nil,
                index = type(missingSlots) == "table" and missingSlots.index or nil,
                slot = type(missingSlots) == "table" and missingSlots.index or nil,
                generation = type(missingSlots) == "table" and missingSlots.generation or nil,
                stage = type(missingSlots) == "table" and missingSlots.reason or nil })
        end
        beamjoy_avalancheDiagnostics.propFailure(old, planError, { expected = expectedPoolSize, actual = #old.props,
            phase = state.phase, vid = type(missingSlots) == "table" and missingSlots.vid or nil })
        cleanupProps()
        return false, old.propFailure
    end
    local allPoints, inclineError = beamjoy_avalanchePlacement.inclineSpawnPoints(old.route, old.propProfile, declaredPoolSize, maxPoolSize)
    local points
    if allPoints then
        points = {}
        for i, item in ipairs(assignedPlan) do
            local point = allPoints[tonumber(item.index) or i]
            if not point then points = nil; inclineError = "route_profile_invalid"; break end
            points[i] = point
        end
    end
    if not points then
        local inclineCodes = {
            route_data_invalid = "prop_incline_route_invalid",
            no_uphill_segment = "prop_incline_no_uphill_segment",
            incline_too_narrow = "prop_incline_too_narrow",
            route_profile_invalid = "prop_route_profile_invalid",
        }
        beamjoy_avalancheDiagnostics.propFailure(old, inclineCodes[inclineError] or "prop_incline_unavailable", {
            reason = inclineError, sampleCount = old.route and old.route.samples and #old.route.samples or 0,
            trackLength = old.route and old.route.length or nil,
        })
        cleanupProps()
        return false, old.propFailure
    end
    if #missingSlots > 0 and not old.propsFailed then
        local allPads, padError = old.reservedPads, nil
        if type(allPads) ~= "table" or #allPads ~= declaredPoolSize then
            allPads, padError = beamjoy_avalanchePlacement.reservePadPoints(old.route, old.offsetX, declaredPoolSize, old.padSpec, maxPoolSize)
        end
        if not allPads then
            local now = GetCurrentTimeMillis()
            old.padWaitStartedAt = old.padWaitStartedAt or now
            if #old.props == 0 and now - old.padWaitStartedAt < PROP_COLLISION_WAIT_MS then
                return false, beamjoy_avalancheDiagnostics.diagnostic("prop_sync_pending", { phase = state.phase,
                    reason = "pad_geometry_not_ready", stage = padError, poolSize = declaredPoolSize })
            end
            beamjoy_avalancheDiagnostics.propFailure(old, padError, { phase = state.phase, reason = padError,
                sampleCount = #old.route.samples, poolSize = declaredPoolSize, offsetX = old.offsetX })
            cleanupProps()
            return false, old.propFailure
        end
        old.padWaitStartedAt = nil
        old.reservedPads = allPads
        local pads = {}
        for i, item in ipairs(assignedPlan) do
            pads[i] = allPads[tonumber(item.index) or i]
            if not pads[i] then
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_pad_index_invalid", { index = item.index })
                cleanupProps()
                return false, old.propFailure
            end
        end
        old.spawningProps = true
        local playerVehicleOk, playerVehicle = pcall(function() return be:getPlayerVehicle(0) end)
        local playerVehicleIsProp = playerVehicleOk and playerVehicle
            and isCatalogModel(state, playerVehicle.jbeam)
        if playerVehicleOk and playerVehicle and type(playerVehicle.getID) == "function" then
            local identityOk, identity = pcall(function()
                return beamjoy_vehicles.getVehicle(playerVehicle:getID(), true)
            end)
            playerVehicleIsProp = playerVehicleIsProp or
                (identityOk and identity and identity.type == beamjoy_vehicles.TYPES.PROP)
        end
        if not playerVehicleOk or not playerVehicle or playerVehicleIsProp then
            local code = not playerVehicleOk and "prop_player_vehicle_query_failed"
                or not playerVehicle and "prop_player_vehicle_missing" or "prop_player_vehicle_is_prop"
            beamjoy_avalancheDiagnostics.propFailure(old, code, { error = not playerVehicleOk and "getPlayerVehicle failed" or nil })
            old.spawningProps = false
            return false, old.propFailure
        end
        -- Capture per spawn batch, not per track. The player may select another car between rounds.
        old.playerVehicleBeforeProps = playerVehicle
        local now = type(GetCurrentTimeMillis) == "function" and GetCurrentTimeMillis() or 0
        old.collisionWaitStartedAt = old.collisionWaitStartedAt or now
        local collisionDeadline = old.collisionWaitStartedAt + PROP_COLLISION_WAIT_MS
        if old.collisionNextPollAt and now < old.collisionNextPollAt then
            old.spawningProps = false
            return false, beamjoy_avalancheDiagnostics.diagnostic("prop_sync_pending", { reason = "collision_not_ready" })
        end
        local surfaces = {}
        for i, point in ipairs(points) do
            local pointContext = { index = i, x = point.x, y = point.y, z = point.z }
            local surfaceOk, surface = pcall(function()
                return be:getSurfaceHeightBelow(vec3(point.x, point.y, point.z + 5))
            end)
            if not surfaceOk then
                pointContext.error = beamjoy_avalancheDiagnostics.boundedError(surface)
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_surface_query_failed", pointContext)
                break
            end
            if type(surface) ~= "number" or surface ~= surface or surface == math.huge or surface == -math.huge then
                pointContext.valueType, pointContext.value = type(surface), beamjoy_avalancheDiagnostics.boundedError(surface)
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_surface_height_invalid", pointContext)
                break
            end
            local surfaceDelta = surface - point.z
            if math.abs(surfaceDelta) > 2 then
                if now < collisionDeadline then
                    old.collisionNextPollAt = math.min(now + PROP_COLLISION_POLL_MS, collisionDeadline)
                    old.spawningProps = false
                    return false, beamjoy_avalancheDiagnostics.diagnostic("prop_sync_pending", { reason = "collision_not_ready", index = i })
                end
                old.collisionWaitStartedAt, old.collisionNextPollAt = nil, nil
                pointContext.expected, pointContext.actual, pointContext.delta = point.z, surface, surfaceDelta
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_surface_height_mismatch", pointContext)
                break
            end
            surfaces[i] = surface
        end
        if old.propsFailed then
            old.spawningProps = false
            old.collisionWaitStartedAt, old.collisionNextPollAt = nil, nil
            cleanupProps()
            return false, old.propFailure
        end
        old.collisionWaitStartedAt, old.collisionNextPollAt = nil, nil
        local existingSlots = {}
        for _, entry in ipairs(old.props) do existingSlots[entry.poolIndex] = true end
        for i, item in ipairs(assignedPlan) do
            if not existingSlots[tonumber(item.index)] then
            local point = points[i]
            local pointContext = { index = i, x = point.x, y = point.y, z = point.z }
            local surface = surfaces[i]
            local model, config = item.model, item.config
            local referenceHeight = 0
            local speedTolerance = PAD_SPEED_TOLERANCE
            local landingOffset
            local candidate = findCatalogEntry(state, model, config)
            local releaseSpeed = candidate and boundedReleaseSpeed(
                type(candidate.releaseSpeedByTrack) == "table"
                    and candidate.releaseSpeedByTrack[old.trackId] or candidate.releaseSpeed)
            if candidate then
                if type(candidate.measuredBounds) == "table" and type(candidate.centerToRef) == "table"
                    and finiteNumber(candidate.measuredBounds.z) and finiteNumber(candidate.centerToRef.z) then
                    referenceHeight = candidate.measuredBounds.z * 0.5 - candidate.centerToRef.z
                end
                speedTolerance = boundedPadSpeedTolerance(candidate.padSpeedTolerance)
                landingOffset = boundedPadLandingOffset(candidate.padLandingOffset)
            end
            local padTarget = { x = pads[i].x, y = pads[i].y,
                z = pads[i].z, surfaceZ = pads[i].surfaceZ }
            if landingOffset ~= nil and padTarget.surfaceZ ~= nil and referenceHeight > 0 then
                padTarget.z = padTarget.surfaceZ + referenceHeight + landingOffset
            end
            local transformOk, opt = pcall(function()
                local direction = propDirection(old)
                local pos = vec3(padTarget.x, padTarget.y, padTarget.z)
                return { pos = pos, rot = quatFromDir(direction, vec3(0, 0, 1)),
                    config = config, autoEnterVehicle = false }
            end)
            if not transformOk then
                pointContext.error = beamjoy_avalancheDiagnostics.boundedError(opt)
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_transform_failed", pointContext)
                break
            end
            local object, spawnCode, spawnError = spawnProp(model, opt)
            if not object then
                pointContext.model, pointContext.config, pointContext.error = model, config, spawnError
                beamjoy_avalancheDiagnostics.propFailure(old, spawnCode, pointContext)
                break
            end
            -- Own the exact object before any fallible post-spawn operation so cleanup can always
            -- remove it, including when the initial VE freeze command fails.
            local idOk, vid = pcall(function() return object:getID() end)
            if not idOk or not usableVehicleID(vid) then
                old.props[#old.props + 1] = { vid = vid, object = object, model = model, config = config }
                beamjoy_avalancheDiagnostics.propFailure(old, idOk and "prop_vid_invalid" or "prop_vid_unavailable", {
                    index = i, valueType = type(vid), error = not idOk and beamjoy_avalancheDiagnostics.boundedError(vid) or nil,
                })
                beamjoy_avalancheDiagnostics.cleanupError("track spawned prop", idOk and "invalid object id" or vid)
                break
            end
            local entry = { vid = vid, object = object, ownerID = localID, model = model, config = config,
                sessionId = old.sessionId, round = old.propsRound, epoch = old.propsEpoch,
                trackId = old.trackId, arenaOffsetX = old.offsetX,
                slotGeneration = tonumber(item.generation), poolGeneration = old.poolGeneration,
                planSessionId = item.sessionId,
                planRound = tonumber(item.round), planEpoch = tonumber(item.planEpoch),
                poolIndex = tonumber(item.index) or i, cycle = 1, status = "HELD",
                padReferenceHeight = referenceHeight,
                padSpeedTolerance = speedTolerance,
                padPoint = padTarget,
                releaseSpeed = releaseSpeed,
                spawnPoint = { x = point.x, y = point.y, z = surface + (point.height or 1) } }
            old.props[#old.props + 1] = entry
            end
        end
        old.spawningProps = false
        local before = old.playerVehicleBeforeProps
        local currentVehicleOk, currentVehicle = pcall(function() return be:getPlayerVehicle(0) end)
        if before and currentVehicleOk and currentVehicle ~= before then
            pcall(function() be:enterVehicle(0, before) end)
            beamjoy_avalancheDiagnostics.propFailure(old, "prop_player_vehicle_changed", {
                beforeVID = type(before.getID) == "function" and select(2, pcall(before.getID, before)) or nil,
                currentVID = currentVehicle and type(currentVehicle.getID) == "function"
                    and select(2, pcall(currentVehicle.getID, currentVehicle)) or nil,
            })
            cleanupProps()
            return false, old.propFailure
        end
        if old.propsFailed or #old.props ~= expectedPoolSize then
            cleanupProps()
            if not old.propFailure then
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props })
            end
            return false, old.propFailure
        end
    end
    local reconciled, reconcileCode = reconcileOwnedPool(old, assignedPlan, localID, false)
    if not reconciled then
        beamjoy_avalancheDiagnostics.propFailure(old, reconcileCode, { expected = expectedPoolSize, actual = #old.props })
        cleanupProps()
        return false, old.propFailure
    end
    if isPreparationPhase(state) then
        local wasReady = old.propsReady == true
        old.propsReady = false
        if #old.props ~= expectedPoolSize then
            beamjoy_avalancheDiagnostics.propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props, phase = state.phase })
            cleanupProps()
            return false, old.propFailure
        end
        local allConfirmed, pending, pendingReason, pendingVID, pendingSlot, pendingGeneration = true, false, nil, nil, nil, nil
        for _, entry in ipairs(old.props) do
            local object, registry, identity = registeredProp(entry)
            if identity == "pending" then
                pending = true
                pendingReason = pendingReason or "network_registration_pending"
                pendingVID = pendingVID or entry.vid
                pendingSlot, pendingGeneration = pendingSlot or entry.poolIndex, pendingGeneration or entry.slotGeneration
                allConfirmed = false
            elseif not object or not registry then
                local code = beamjoy_avalancheDiagnostics.identityFailureCode(identity)
                beamjoy_avalancheDiagnostics.propFailure(old, code, { vid = entry.vid, phase = state.phase })
                cleanupProps()
                return false, old.propFailure
            else
                local stable, stableCode = stableOnPad(entry, object, GetCurrentTimeMillis())
                if not stable then
                    if wasReady then
                        beamjoy_avalancheDiagnostics.propFailure(old, "prop_pad_departed", { vid = entry.vid,
                            index = entry.poolIndex, generation = entry.slotGeneration, phase = state.phase,
                            reason = stableCode })
                        cleanupProps()
                        return false, old.propFailure
                    end
                    if stable ~= false or stableCode == "prop_velocity_unavailable" then
                        pending = true
                        pendingReason = pendingReason or stableCode
                        pendingVID = pendingVID or entry.vid
                        pendingSlot, pendingGeneration = pendingSlot or entry.poolIndex, pendingGeneration or entry.slotGeneration
                        allConfirmed = false
                    else
                        beamjoy_avalancheDiagnostics.propFailure(old, stableCode, { vid = entry.vid, index = entry.poolIndex, slot = entry.poolIndex,
                            generation = entry.slotGeneration, phase = state.phase })
                        cleanupProps()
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
    elseif state.phase == "ACTIVE" and not old.propsReleased then
        if #old.props ~= expectedPoolSize then
            beamjoy_avalancheDiagnostics.propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props, phase = state.phase })
            cleanupProps()
            return false, old.propFailure
        end
        -- ACTIVE may be the first client snapshot after reconnect/restart. The pool starts frozen
        -- but still must pass the same exact-identity/registration gate before release.
        local allConfirmed, pending, pendingReason, pendingVID, pendingSlot, pendingGeneration = true, false, nil, nil, nil, nil
        for _, entry in ipairs(old.props) do
            local object, registry, identity = registeredProp(entry)
            if identity == "pending" then
                if entry.releaseToken then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_registration_lost_after_release", {
                        vid = entry.vid, phase = state.phase,
                    })
                    cleanupProps()
                    return false, old.propFailure
                end
                pending, allConfirmed = true, false
                pendingReason = pendingReason or "network_registration_pending"
                pendingVID = pendingVID or entry.vid
                pendingSlot, pendingGeneration = pendingSlot or entry.poolIndex, pendingGeneration or entry.slotGeneration
            elseif not object or not registry then
                local code = beamjoy_avalancheDiagnostics.identityFailureCode(identity)
                beamjoy_avalancheDiagnostics.propFailure(old, code, { vid = entry.vid, phase = state.phase })
                cleanupProps()
                return false, old.propFailure
            elseif not old.propsReady then
                local stable, stableCode = stableOnPad(entry, object, GetCurrentTimeMillis())
                if not stable then
                    if stable ~= false or stableCode == "prop_velocity_unavailable" then
                        pending, allConfirmed = true, false
                        pendingReason = pendingReason or stableCode
                        pendingVID = pendingVID or entry.vid
                        pendingSlot, pendingGeneration = pendingSlot or entry.poolIndex, pendingGeneration or entry.slotGeneration
                    else
                        beamjoy_avalancheDiagnostics.propFailure(old, stableCode, { vid = entry.vid, index = entry.poolIndex, slot = entry.poolIndex,
                            generation = entry.slotGeneration, phase = state.phase })
                        cleanupProps()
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
            cleanupProps()
            return false, old.propFailure
        end
        for _, entry in ipairs(old.props) do
            if entry.releaseAckRejected then
                beamjoy_avalancheDiagnostics.propFailure(old, "prop_release_ack_identity_invalid", { vid = entry.vid, phase = state.phase })
                cleanupProps()
                return false, old.propFailure
            end
            if entry.status == "RESETTING" then
                local resetOK, resetCode, detail = progressPropCycleReset(old, entry, now)
                if resetOK == false then
                    local context = resetDiagnostic(entry)
                    context.phase, context.detail = state.phase, detail
                    beamjoy_avalancheDiagnostics.propFailure(old, resetCode, context)
                    cleanupProps()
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
                local stable, stableCode = stableOnPad(entry, entry.object, now)
                if stable == false or stableCode == "prop_pad_unstable" then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_pad_departed", { vid = entry.vid,
                        index = entry.poolIndex, generation = entry.slotGeneration, phase = state.phase,
                        reason = stableCode })
                    cleanupProps()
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
                    cleanupProps()
                    return false, old.propFailure
                end
                entry.releaseQueuedAtMs = now
                entry.status = "RELEASING"
                releasePending, pendingVID = true, pendingVID or entry.vid
            elseif entry.status == "RELEASING" and not entry.releaseAck then
                if now - (entry.releaseQueuedAtMs or now) >= RELEASE_ACK_TIMEOUT_MS then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_release_ack_timeout", { vid = entry.vid, phase = state.phase })
                    cleanupProps()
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
                cleanupProps()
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
                local object, registry, identity = registeredProp(entry)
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
                    cleanupProps()
                    return false, old.propFailure
                end
                local ok, pos = false, nil
                if object then ok, pos = pcall(function()
                    local rawPosition = object:getPosition()
                    return rawPosition and vec3(rawPosition) or nil
                end) end
                if not object then
                    beamjoy_avalancheDiagnostics.propFailure(old, beamjoy_avalancheDiagnostics.identityFailureCode(identity), { vid = entry.vid, phase = state.phase })
                    cleanupProps()
                    return false, old.propFailure
                end
                if not ok then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_position_query_failed", { vid = entry.vid, phase = state.phase })
                    cleanupProps()
                    return false, old.propFailure
                end
                if not pos then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_position_unavailable", { vid = entry.vid, phase = state.phase })
                    cleanupProps()
                    return false, old.propFailure
                end
                if not finiteNumber(pos.x) or not finiteNumber(pos.y) or not finiteNumber(pos.z) then
                    beamjoy_avalancheDiagnostics.propFailure(old, "prop_position_invalid", { vid = entry.vid, phase = state.phase })
                    cleanupProps()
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
function M.poolReplicasReady(state)
    if type(state) ~= "table" then return false end
    if type(state.poolPlan) ~= "table" or #state.poolPlan == 0 then return false end
    local vehicles = beamjoy_vehicles and beamjoy_vehicles.vehicles
    if type(vehicles) ~= "table" then return false end
    for _, item in ipairs(state.poolPlan) do
        local expected = tostring(item.ownerID) .. "-" .. tostring(item.networkVID or "")
        if item.status ~= "HELD" or not usableVehicleID(tonumber(item.networkVID)) then return false end
        local found = false
        for _, registry in pairs(vehicles) do
            local stableIDMatches = registry and registryServerKey(registry, item.ownerID) == expected
            if registry and stableIDMatches and registry.type == beamjoy_vehicles.TYPES.PROP
                and tonumber(registry.ownerID) == tonumber(item.ownerID) and registry.veh then
                found = true
                break
            end
        end
        if not found then return false end
    end
    return true
end
function M.getActiveOwnedProp(state, vehicleId)
    if not current or not current.ready or current.sessionId ~= state.sessionId
        or current.propsRound ~= state.round or current.propsEpoch ~= tonumber(state.epoch)
        or state.phase ~= "ACTIVE" or not current.propOwner then return nil end
    for _, entry in ipairs(current.props or {}) do
        if entry.vid == vehicleId then return registeredProp(entry) end
    end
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
