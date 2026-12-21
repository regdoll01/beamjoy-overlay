local M = {}
local current
local placement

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
local RETURN_MOVE_INTERVAL_MS = 500
local cleanupProps, pollRetiredProps
local nextReleaseToken = 0
local nextParticipantHoldToken = 0
local pendingSinceMs = {}
local pendingSinceCount = 0
local pendingSinceSequence = 0
local activeDiagnosticScope
local activeDiagnosticScopeKey
local RELEASE_ACK_TIMEOUT_MS = 3000
local PARTICIPANT_HOLD_TIMEOUT_MS = 3000
local PROP_CYCLE_RESET_TIMEOUT_MS = 5000
local PROP_CYCLE_RESET_ACK_RETRY_MS = 250
local PROP_CYCLE_COOLDOWN_MS = 1500
-- The reserve pad footprint accommodates the measured enabled props.
local ROCK_HALF_WIDTH, ROCK_HALF_LENGTH, ROCK_HALF_HEIGHT = 0.62, 0.61, 0.58
local PAD_GAP, PAD_SURFACE_TOLERANCE = 0.5, 0.25
local PAD_STABLE_MS, PAD_POSITION_TOLERANCE, PAD_SPEED_TOLERANCE = 500, 0.35, 0.05
local PAD_SURFACE_BELOW_TOLERANCE, PAD_SURFACE_ABOVE_TOLERANCE = 0.25, 0.35
local PAD_LENGTH, PAD_WIDTH, PAD_THICKNESS = 12, 10, 1
local PAD_HALF_LENGTH, PAD_HALF_WIDTH = PAD_LENGTH * 0.5, PAD_WIDTH * 0.5
local PAD_GRID_COLS, PAD_GRID_ROWS = 4, 3
local PAD_MATERIAL_NAME = "bj_avalanche_reserve_pad"
local PAD_TRIGGER_MARGIN = 1.0

-- ==== Validation, catalog lookup & bounded diagnostics ====
local function diagnosticKey(...)
    local encoded = {}
    for index = 1, select("#", ...) do
        local value = select(index, ...)
        local rendered = value == nil and "-" or tostring(value)
        encoded[index] = tostring(#rendered) .. ":" .. rendered
    end
    return table.concat(encoded, "|")
end
local function clearPendingSince(scopeKey)
    for key, entry in pairs(pendingSinceMs) do
        if scopeKey == nil or entry.scopeKey == scopeKey then
            pendingSinceMs[key] = nil
            pendingSinceCount = math.max(0, pendingSinceCount - 1)
        end
    end
end
local function pendingDiagnosticIdentity(context)
    local scope = activeDiagnosticScope or {}
    local identity = {
        reason = context.reason,
        sessionId = context.sessionId or scope.sessionId,
        round = context.round or scope.round,
        epoch = context.epoch or scope.epoch,
        poolGeneration = context.poolGeneration or scope.poolGeneration,
        generation = context.generation,
        vid = context.vid,
        slot = context.index or context.slot,
    }
    identity.scopeKey = diagnosticKey(identity.sessionId, identity.round, identity.epoch,
        identity.poolGeneration)
    identity.baseKey = diagnosticKey(identity.reason, identity.sessionId, identity.round,
        identity.epoch, identity.poolGeneration, identity.vid, identity.slot)
    identity.key = diagnosticKey(identity.reason, identity.sessionId, identity.round,
        identity.epoch, identity.poolGeneration, identity.generation, identity.vid, identity.slot)
    return identity
end
local function evictOldestPendingSince()
    local oldestKey, oldestSequence
    for key, entry in pairs(pendingSinceMs) do
        if oldestSequence == nil or entry.sequence < oldestSequence then
            oldestKey, oldestSequence = key, entry.sequence
        end
    end
    if oldestKey then
        pendingSinceMs[oldestKey] = nil
        pendingSinceCount = math.max(0, pendingSinceCount - 1)
    end
end
local function status(code)
    return { code = code }
end
local function diagnostic(code, context)
    if type(context) == "table" and type(context.reason) == "string" then
        local identity = pendingDiagnosticIdentity(context)
        for key, entry in pairs(pendingSinceMs) do
            if entry.baseKey == identity.baseKey and key ~= identity.key then
                pendingSinceMs[key] = nil
                pendingSinceCount = math.max(0, pendingSinceCount - 1)
            end
        end
        for field, value in pairs({ sessionId = identity.sessionId, round = identity.round,
            epoch = identity.epoch, poolGeneration = identity.poolGeneration }) do
            if context[field] == nil and value ~= nil then context[field] = value end
        end
        local now
        if type(GetCurrentTimeMillis) == "function" then
            local ok, value = pcall(GetCurrentTimeMillis)
            if ok then now = value end
        end
        if type(now) == "number" and now == now and now ~= math.huge and now ~= -math.huge then
            local entry = pendingSinceMs[identity.key]
            if code == "prop_sync_pending" then
                if not entry then
                    if pendingSinceCount >= 64 then evictOldestPendingSince() end
                    pendingSinceSequence = pendingSinceSequence + 1
                    entry = { started = now, sequence = pendingSinceSequence,
                        baseKey = identity.baseKey, scopeKey = identity.scopeKey }
                    pendingSinceMs[identity.key] = entry
                    pendingSinceCount = pendingSinceCount + 1
                end
                context.waitMs = math.max(0, now - entry.started)
            elseif entry then
                context.waitMs = math.max(0, now - entry.started)
                pendingSinceMs[identity.key] = nil
                pendingSinceCount = math.max(0, pendingSinceCount - 1)
            end
            context.stage = context.stage or context.reason
        end
    end
    return { code = code, context = context }
end
local function identityFailureCode(identity)
    local codes = {
        prop_object_lookup_failed = "prop_object_lookup_failed",
        prop_object_missing = "prop_object_missing",
        prop_object_replaced = "prop_object_replaced",
        prop_model_changed = "prop_model_changed",
        prop_registry_lookup_failed = "prop_registry_lookup_failed",
        prop_registry_not_local = "prop_registry_not_local",
        prop_registry_wrong_type = "prop_registry_wrong_type",
        prop_registration_locality_invalid = "prop_registration_locality_invalid",
        prop_registration_type_invalid = "prop_registration_type_invalid",
        prop_registration_object_mismatch = "prop_registration_object_mismatch",
        prop_registration_lost = "prop_registration_lost",
        prop_pool_generation_changed = "prop_pool_generation_changed",
        prop_registration_owner_mismatch = "prop_registration_owner_mismatch",
        prop_registration_identity_mismatch = "prop_registration_identity_mismatch",
        prop_pool_entry_mismatch = "prop_pool_entry_mismatch",
    }
    return codes[identity] or "prop_object_identity_invalid"
end
local function propFailure(record, code, context)
    record.propsFailed = true
    record.propFailure = diagnostic(code, context)
    return record.propFailure
end
local function boundedError(value)
    local message = tostring(value or "unknown")
    message = message:gsub("[%c]", " ")
    return message:sub(1, 160)
end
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
local function cleanupError(operation, err)
    if type(log) == "function" then pcall(log, "E", "BeamJoy Avalanche", operation .. " failed: " .. tostring(err)) end
end
local function cleanup()
    clearPendingSince()
    local old = current
    if not old then return true end
    old.ready = false
    if cleanupProps then cleanupProps() end
    local failed = false
    if old.prefabSpawned and not old.prefabRemoved then
        if type(removePrefab) == "function" then
            local ok, result = pcall(removePrefab, old.trackName)
            if ok and result ~= false then old.prefabRemoved = true
            else failed = true; cleanupError("removePrefab", ok and "returned false" or result) end
        else
            failed = true; cleanupError("removePrefab", "API unavailable")
        end
    end
    if old.builder and not old.trackRemoved then
        if type(old.builder.removeTrack) == "function" then
            local ok, result = pcall(old.builder.removeTrack)
            if ok and result ~= false then old.trackRemoved = true
            else failed = true; cleanupError("builder.removeTrack", ok and "returned false" or result) end
        else
            failed = true; cleanupError("builder.removeTrack", "API unavailable")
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
            cleanupError("deletePadMesh", delOk and "returned false" or delRes)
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
            cleanupError("reloadPadCollision", reloadOk and "returned false" or reloadRes)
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

local function clearPropGhostProtection(vid)
    if type(async) == "table" and type(async.removeTask) == "function" then
        async.removeTask("ghostRespawnProtect-" .. vid)
        async.removeTask("ghostRespawnProtectForce-" .. vid)
    end
    if beamjoy_vehicles and type(beamjoy_vehicles.setGhostReason) == "function" then
        for _, reason in ipairs({ "respawn", "zone", "nonRacer", "collisionsDisabled" }) do
            beamjoy_vehicles.setGhostReason(vid, reason, false, true)
        end
    end
end

local function stopAvalanchePropGhost(entry)
    if not entry or not usableVehicleID(entry.vid) then return end
    if type(async) == "table" and type(async.removeTask) == "function" then
        async.removeTask("avalanchePropGhost-" .. entry.vid)
    end
    if beamjoy_vehicles and type(beamjoy_vehicles.setGhostReason) == "function" then
        beamjoy_vehicles.setGhostReason(entry.vid, "avalancheProp", false, true)
    end
end

local function startAvalanchePropGhost(entry, seconds)
    if not finiteNumber(seconds) or seconds <= 0
        or type(async) ~= "table" or type(async.delayTask) ~= "function"
        or not beamjoy_vehicles or type(beamjoy_vehicles.setGhostReason) ~= "function" then
        stopAvalanchePropGhost(entry)
        return
    end
    if type(async.removeTask) == "function" then
        async.removeTask("avalanchePropGhost-" .. entry.vid)
    end
    beamjoy_vehicles.setGhostReason(entry.vid, "avalancheProp", true)
    async.delayTask(function()
        local ok, live = pcall(function() return be:getObjectByID(entry.vid) end)
        if ok and live == entry.object then stopAvalanchePropGhost(entry) end
    end, seconds * 1000, "avalanchePropGhost-" .. entry.vid)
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
        clearPropGhostProtection(entry.vid)
        startAvalanchePropGhost(entry, current and current.propGhostSec or 3)
    end
    return object, registry
end

local frozenVelocity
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
    local speed = frozenVelocity(object)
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
    local speed = entry.object and frozenVelocity(entry.object)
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
                -- diagnostic retains the exact VID and phase context.
                retained[#retained + 1] = entry
            elseif liveObject and liveObject ~= entry.object then
                -- Let the phase validator report substitution with its original
                -- identity diagnostic; never treat a reused VID as a vacant slot.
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

frozenVelocity = function(object)
    local ok, velocity = pcall(function() return object:getVelocity() end)
    if not ok or not velocity then return nil end
    local gotLength, length = pcall(function() return velocity:length() end)
    if gotLength and type(length) == "number" then return length end
    if type(velocity) == "table" and type(velocity.x) == "number" and
        type(velocity.y) == "number" and type(velocity.z) == "number" then
        return math.sqrt(velocity.x * velocity.x + velocity.y * velocity.y + velocity.z * velocity.z)
    end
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
    if not object then return false, identityFailureCode(identity) end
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
    if not ok or result == false then return false, "prop_transform_failed", boundedError(result) end
    if callback then
        local queued, err = pcall(function() object:queueLuaCommand(callback) end)
        if not queued then return false, "prop_transform_ack_command_failed", boundedError(err) end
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
            or identityFailureCode(identity or "prop_registration_locality_invalid")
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
    if not ok then return false, "prop_impulse_failed", boundedError(result) end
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
                propFailure(record, "prop_release_ack_timeout", { vid = entry.vid, phase = "ACTIVE" })
                cleanupProps()
                return false
            end
            entry.releaseAck = true
            local profile = record.propProfile
            local impulseApplied, impulseCode, impulseDetail = applyPropReleaseImpulse(record, entry, profile)
            if not impulseApplied then
                propFailure(record, impulseCode, { vid = entry.vid, phase = "ACTIVE", cycle = entry.cycle,
                    detail = impulseDetail })
                cleanupProps()
                return false
            end
            entry.releaseComplete = true
            entry.status = "RELEASED"
            startAvalanchePropGhost(entry, record.propGhostSec or 3)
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
            startAvalanchePropGhost(entry, record.propGhostSec or 3)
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
        return false, identityFailureCode(identity or "prop_registration_locality_invalid")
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
            if not queued then return false, "prop_transform_ack_command_failed", boundedError(err) end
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
        cleanupError("delete exact prop", deleteOk and "returned false" or result)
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
        stopAvalanchePropGhost(entry)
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
            cleanupError("delete spawn denied by authorization hook", deleted and "returned false" or result)
        end
    end
    if not ok then
        restoreAuthHook()
        return nil, "prop_spawn_exception", boundedError(object)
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
    return nil, "prop_spawn_rejected", boundedError(object)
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
local function inclineSpawnPoints(route, profile, poolSize, maxPoolSize)
    maxPoolSize = maxPoolSize or DEFAULT_PROP_POOL_SIZE_MAX
    if type(route) ~= "table" or type(route.samples) ~= "table" or type(route.forward) ~= "table"
        or type(route.start) ~= "table" then return nil, "route_data_invalid" end
    local best, bestZ
    for i = 2, #route.samples do
        local a, b = route.samples[i - 1], route.samples[i]
        local distance = b.progress - a.progress
        local slope = distance > 0 and (b.z - a.z) / distance or 0
        -- Forward travels uphill on supported Avalanche tracks. Select the highest actual
        -- inclined spline segment, never editor-space or the flat finish plateau.
        if slope > 0.12 and (not bestZ or b.z > bestZ) then best, bestZ = { a = a, b = b, slope = slope }, b.z end
    end
    if not best then return nil, "no_uphill_segment" end
    local width = math.min(best.a.width or route.width or 10, best.b.width or route.width or 10)
    if width < 5 then return nil, "incline_too_narrow" end
    local points = {}
    local progressSamples = type(profile) == "table" and type(profile.spawnProgress) == "table"
        and profile.spawnProgress or nil
    local pointCount = poolSize
    if not finiteNumber(pointCount) or pointCount < 1 or pointCount > maxPoolSize then
        return nil, "route_profile_invalid"
    end
    for i = 1, pointCount do
        local fraction
        if progressSamples and #progressSamples >= poolSize then
            fraction = tonumber(progressSamples[i])
        elseif progressSamples and #progressSamples >= 2 then
            fraction = tonumber(progressSamples[1]) + (tonumber(progressSamples[#progressSamples])
                - tonumber(progressSamples[1])) * ((i - 1) / math.max(1, poolSize - 1))
        else
            fraction = 0.78 - (i - 1) * 0.12
        end
        if not finiteNumber(fraction) or fraction <= 0 or fraction >= 1 then return nil, "route_profile_invalid" end
        local progress = best.a.progress + (best.b.progress - best.a.progress) * fraction
        local height = best.a.z + (best.b.z - best.a.z) * fraction
        local lane = (i - (poolSize + 1) / 2) * math.min(1.35, width / (poolSize + 1))
        points[i] = {
            x = route.start.x + route.forward.x * progress + route.forward.y * lane,
            y = route.start.y + route.forward.y * progress - route.forward.x * lane,
            z = height,
            slope = best.slope,
        }
    end
    local lift = type(profile) == "table" and tonumber(profile.height) or 1
    if not finiteNumber(lift) or lift < 0 or lift > 10 then return nil, "route_profile_invalid" end
    for _, point in ipairs(points) do point.height = lift end
    return points
end

local function arenaBounds(offsetX)
    return {
        minX = offsetX - 1000,
        maxX = offsetX + 1400,
        minY = -1300,
        maxY = 1400,
        minZ = 200,
        maxZ = 900,
    }
end

-- Compare live reset-trigger centers to the two vetted prefab assets after translation.
-- Fail before creating any network props if the engine did not move the child objects.
local resetTriggers = {
    Bumps = {
        { 199.783981, -194.433517, 255.235764, scale = { 12.8787107, 12.1229496, 18.0022717 } },
        { 199.783981, 194.65657, 245.712494, scale = { 176.423401, 1000, 5.18234634 } },
    },
    ["Straight Up"] = {
        { 185.459076, 404.60672, 643.588684, scale = { 25.7749157, 3.55912304, 6.633008 },
            rotationMatrix = { 0.973101139, -0.230378345, 0, 0.230378345, 0.973101139, 0, 0, 0, 1 } },
        { 158.345215, 308.204529, 636.93396, scale = { 433.176758, 1000, 6.633008 },
            rotationMatrix = { 0.973101139, -0.230378345, 0, 0.230378345, 0.973101139, 0, 0, 0, 1 } },
    },
}

local function normalize2D(x, y, fallbackX, fallbackY)
    local len = finiteNumber(x) and finiteNumber(y) and math.sqrt(x * x + y * y) or 0
    if len > 1e-6 then return { x = x / len, y = y / len } end
    return { x = fallbackX, y = fallbackY }
end

local function parseTriggerRotation(child, preset)
    if child and type(child.getTransform) == "function" then
        local ok, transform = pcall(function() return child:getTransform() end)
        if ok and transform and type(transform.getColumn) == "function" then
            local c0Ok, c0 = pcall(function() return transform:getColumn(0) end)
            local c1Ok, c1 = pcall(function() return transform:getColumn(1) end)
            if c0Ok and c0 and c1Ok and c1 and finiteNumber(c0.x) and finiteNumber(c0.y)
                and finiteNumber(c1.x) and finiteNumber(c1.y) then
                local ax = normalize2D(c0.x, c0.y, 1, 0)
                local ay = normalize2D(c1.x, c1.y, -ax.y, ax.x)
                return ax, ay, math.abs(tonumber(c0.z) or 0), math.abs(tonumber(c1.z) or 0), 1
            end
        end
    end
    local matrix = child and type(child.getRotationMatrix) == "function"
        and select(2, pcall(function() return child:getRotationMatrix() end))
        or (child and type(child.rotationMatrix) == "table" and child.rotationMatrix)
        or (preset and preset.rotationMatrix)
    if type(matrix) == "table" and #matrix >= 9 then
        local ax = normalize2D(tonumber(matrix[1]), tonumber(matrix[4]), 1, 0)
        local ay = normalize2D(tonumber(matrix[2]), tonumber(matrix[5]), -ax.y, ax.x)
        return ax, ay, math.abs(tonumber(matrix[7]) or 0), math.abs(tonumber(matrix[8]) or 0),
            math.abs(tonumber(matrix[9]) or 1)
    end
    return { x = 1, y = 0 }, { x = 0, y = 1 }, 0, 0, 1
end

local function collectResetTriggers(trackId, offsetX)
    local boxes = {}
    local presets = trackId and resetTriggers[trackId] or nil
    for i, name in ipairs({ "avalancheResetTrigger", "avalancheResetTrigger1" }) do
        local preset = presets and presets[i] or nil
        local child
        if scenetree and type(scenetree.findObject) == "function" then
            local ok, found = pcall(scenetree.findObject, name)
            if ok then child = found end
        end
        local box
        if child then
            local posOk, pos = pcall(function() return child:getPosition() end)
            local scale
            if type(child.getScale) == "function" then
                local sOk, x, y, z = pcall(function()
                    local s = child:getScale()
                    return s.x, s.y, s.z
                end)
                if sOk and finiteNumber(x) and finiteNumber(y) and finiteNumber(z) then
                    scale = { math.abs(x), math.abs(y), math.abs(z) }
                end
            end
            if not scale and type(child.getWorldBox) == "function" then
                local wbOk, wb = pcall(function() return child:getWorldBox() end)
                local minV = wbOk and wb and (wb.minExtents or wb.min) or nil
                local maxV = wbOk and wb and (wb.maxExtents or wb.max) or nil
                if minV and maxV and finiteNumber(minV.x) and finiteNumber(maxV.x)
                    and finiteNumber(minV.y) and finiteNumber(maxV.y)
                    and finiteNumber(minV.z) and finiteNumber(maxV.z) then
                    box = {
                        cx = (minV.x + maxV.x) * 0.5,
                        cy = (minV.y + maxV.y) * 0.5,
                        minZ = minV.z,
                        maxZ = maxV.z,
                        hx = (maxV.x - minV.x) * 0.5,
                        hy = (maxV.y - minV.y) * 0.5,
                        ax = { x = 1, y = 0 },
                        ay = { x = 0, y = 1 },
                    }
                end
            end
            if not box and posOk and pos and finiteNumber(pos.x) and finiteNumber(pos.y)
                and finiteNumber(pos.z) then
                scale = scale or (preset and preset.scale) or { 1, 1, 1 }
                local ax, ay, axz, ayz, azz = parseTriggerRotation(child, preset)
                local hx, hy, hz = scale[1] * 0.5, scale[2] * 0.5, scale[3] * 0.5
                local extentZ = axz * hx + ayz * hy + azz * hz
                box = {
                    cx = pos.x, cy = pos.y,
                    minZ = pos.z - extentZ, maxZ = pos.z + extentZ,
                    hx = hx, hy = hy, ax = ax, ay = ay,
                }
            end
        elseif preset then
            local ax, ay, axz, ayz, azz = parseTriggerRotation(nil, preset)
            local scale = preset.scale or { 1, 1, 1 }
            local hx, hy, hz = scale[1] * 0.5, scale[2] * 0.5, scale[3] * 0.5
            local extentZ = axz * hx + ayz * hy + azz * hz
            box = {
                cx = preset[1] + (offsetX or 0), cy = preset[2],
                minZ = preset[3] - extentZ, maxZ = preset[3] + extentZ,
                hx = hx, hy = hy, ax = ax, ay = ay,
            }
        end
        if box then boxes[#boxes + 1] = box end
    end
    return boxes
end

local function padOverlapsTrigger(padSpec, trigger)
    local padMinZ = padSpec.topZ - PAD_THICKNESS - PAD_TRIGGER_MARGIN
    local padMaxZ = padSpec.topZ + ROCK_HALF_HEIGHT * 2 + PAD_TRIGGER_MARGIN
    if padMaxZ < trigger.minZ or padMinZ > trigger.maxZ then return false end
    local dx, dy = trigger.cx - padSpec.cx, trigger.cy - padSpec.cy
    local padHalfL = PAD_HALF_LENGTH + PAD_TRIGGER_MARGIN
    local padHalfW = PAD_HALF_WIDTH + PAD_TRIGGER_MARGIN
    for _, axis in ipairs({ padSpec.forward, padSpec.right, trigger.ax, trigger.ay }) do
        local dist = math.abs(dx * axis.x + dy * axis.y)
        local padProj = padHalfL * math.abs(padSpec.forward.x * axis.x + padSpec.forward.y * axis.y)
            + padHalfW * math.abs(padSpec.right.x * axis.x + padSpec.right.y * axis.y)
        local trigProj = trigger.hx * math.abs(trigger.ax.x * axis.x + trigger.ax.y * axis.y)
            + trigger.hy * math.abs(trigger.ay.x * axis.x + trigger.ay.y * axis.y)
        if dist > padProj + trigProj then return false end
    end
    return true
end

local function choosePadSpec(route, offsetX, trackId)
    if type(route) ~= "table" or type(route.samples) ~= "table" or #route.samples < 2
        or type(route.start) ~= "table" or type(route.forward) ~= "table"
        or not finiteNumber(route.start.x) or not finiteNumber(route.start.y)
        or not finiteNumber(route.forward.x) or not finiteNumber(route.forward.y)
        or (offsetX ~= 0 and offsetX ~= 2600) then
        return nil, "pad_route_invalid"
    end
    local forwardLen = math.sqrt(route.forward.x * route.forward.x + route.forward.y * route.forward.y)
    if not finiteNumber(forwardLen) or forwardLen < 1e-6 then
        return nil, "pad_route_invalid"
    end
    local forward = { x = route.forward.x / forwardLen, y = route.forward.y / forwardLen }
    local right = { x = forward.y, y = -forward.x }
    local routeLength = finiteNumber(route.length) and route.length
        or (finiteNumber(route.samples[#route.samples].progress) and finiteNumber(route.samples[1].progress)
            and (route.samples[#route.samples].progress - route.samples[1].progress) or nil)
    if not finiteNumber(routeLength) or routeLength < 10 then
        return nil, "pad_candidate_unavailable"
    end
    local maxWidth = finiteNumber(route.width) and route.width or 0
    for _, sample in ipairs(route.samples) do
        if finiteNumber(sample.width) then maxWidth = math.max(maxWidth, sample.width) end
    end
    if not finiteNumber(maxWidth) or maxWidth <= 0 then
        return nil, "pad_route_invalid"
    end
    local bounds = arenaBounds(offsetX)
    local progress = math.min(20, routeLength * 0.5)
    local startZ = finiteNumber(route.start.z) and route.start.z or bounds.minZ
    local baseTopZ = math.max(bounds.minZ + 5, math.min(bounds.maxZ - 20, startZ + 15))
    local triggers = collectResetTriggers(trackId, offsetX)
    for _, side in ipairs({ 1, -1 }) do
        local lateral = side * (maxWidth * 0.5 + 20 + PAD_HALF_WIDTH)
        local cx = route.start.x + forward.x * progress + right.x * lateral
        local cy = route.start.y + forward.y * progress + right.y * lateral
        local corners = {}
        local inBounds = true
        for _, du in ipairs({ -PAD_HALF_LENGTH, PAD_HALF_LENGTH }) do
            for _, dv in ipairs({ -PAD_HALF_WIDTH, PAD_HALF_WIDTH }) do
                local px = cx + forward.x * du + right.x * dv
                local py = cy + forward.y * du + right.y * dv
                if px < bounds.minX or px > bounds.maxX or py < bounds.minY or py > bounds.maxY then
                    inBounds = false
                    break
                end
                corners[#corners + 1] = { x = px, y = py }
            end
            if not inBounds then break end
        end
        if inBounds then
            local topZ = baseTopZ
            local terrainFits = true
            if be and type(be.getSurfaceHeightBelow) == "function" then
                local probeZ = math.min(bounds.maxZ, baseTopZ + 50)
                local probes = { { x = cx, y = cy } }
                for _, corner in ipairs(corners) do probes[#probes + 1] = corner end
                for _, pt in ipairs(probes) do
                    local ok, height = pcall(function()
                        return be:getSurfaceHeightBelow(vec3(pt.x, pt.y, probeZ))
                    end)
                    if ok and finiteNumber(height) then
                        if height + 2 > bounds.maxZ - 20 then
                            terrainFits = false
                            break
                        end
                        topZ = math.max(topZ, height + 2)
                    end
                end
            end
            if terrainFits and topZ - PAD_THICKNESS >= bounds.minZ
                and topZ + ROCK_HALF_HEIGHT * 2 <= bounds.maxZ then
                local candidate = {
                    cx = cx, cy = cy, topZ = topZ, side = side, progress = progress, lateral = lateral,
                    forward = forward, right = right, bounds = bounds,
                }
                local overlaps = false
                for _, trigger in ipairs(triggers) do
                    if padOverlapsTrigger(candidate, trigger) then
                        overlaps = true
                        break
                    end
                end
                if not overlaps then return candidate end
            end
        end
    end
    return nil, "pad_candidate_unavailable"
end

local function ensurePadMaterial()
    if scenetree and type(scenetree.findObject) == "function" then
        local ok, existing = pcall(scenetree.findObject, PAD_MATERIAL_NAME)
        if ok and existing then return PAD_MATERIAL_NAME end
    end
    if type(createObject) ~= "function" then return nil end
    local ok, mat = pcall(createObject, "Material")
    if not ok or not mat then return nil end
    mat.mapTo = PAD_MATERIAL_NAME
    mat.canSave = false
    if type(mat.setField) == "function" then
        mat:setField("diffuseColor", 0, "0.65 0.65 0.62 1")
        mat:setField("colorMap", 0, "core/art/trackBuilder/track_editor_base_d.dds")
        mat:setField("specularPower", 0, "8")
        mat:setField("specular", 0, "0.1 0.1 0.1 1")
        mat:setField("doubleSided", 0, "1")
        mat:setField("translucentBlendOp", 0, "None")
        mat:setField("materialTag0", 0, "beamng")
        mat:setField("groundType", 0, "CONCRETE")
    end
    local regOk, regRes = pcall(function() return mat:registerObject(PAD_MATERIAL_NAME) end)
    local exists = regOk and regRes ~= false and (type(simObjectExists) ~= "function" or simObjectExists(mat))
    if not exists then
        pcall(function() mat:delete() end)
        return nil
    end
    return PAD_MATERIAL_NAME
end

local function buildPadSubmesh(padSpec, materialName)
    local f, r = padSpec.forward, padSpec.right
    local hl, hw, dz = PAD_HALF_LENGTH, PAD_HALF_WIDTH, -PAD_THICKNESS
    local function pt(u, v, z)
        return { x = f.x * u + r.x * v, y = f.y * u + r.y * v, z = z }
    end
    local tfl, tfr = pt(hl, -hw, 0), pt(hl, hw, 0)
    local tbr, tbl = pt(-hl, hw, 0), pt(-hl, -hw, 0)
    local bfl, bfr = pt(hl, -hw, dz), pt(hl, hw, dz)
    local bbr, bbl = pt(-hl, hw, dz), pt(-hl, -hw, dz)
    local sub = { verts = {}, normals = {}, uvs = {}, faces = {}, material = materialName }
    local function addVert(pos, normal, u, v)
        local index = #sub.verts
        sub.verts[index + 1] = { x = pos.x, y = pos.y, z = pos.z }
        sub.normals[index + 1] = { x = normal.x, y = normal.y, z = normal.z }
        sub.uvs[index + 1] = { u = u, v = v }
        return index
    end
    local function addTri(a, b, c)
        local fList = sub.faces
        fList[#fList + 1] = { v = a, n = a, u = a }
        fList[#fList + 1] = { v = b, n = b, u = b }
        fList[#fList + 1] = { v = c, n = c, u = c }
    end
    -- Wound clockwise seen from the outside (same convention as BeamJoy props.lua).
    local function addQuad(aPos, bPos, cPos, dPos, normal, uSpan, vSpan)
        local a = addVert(aPos, normal, 0, 0)
        local b = addVert(bPos, normal, uSpan, 0)
        local c = addVert(cPos, normal, uSpan, vSpan)
        local d = addVert(dPos, normal, 0, vSpan)
        addTri(a, b, c)
        addTri(a, c, d)
    end
    addQuad(tfr, tbr, tbl, tfl, { x = 0, y = 0, z = 1 }, PAD_LENGTH, PAD_WIDTH)
    addQuad(bfl, bbl, bbr, bfr, { x = 0, y = 0, z = -1 }, PAD_LENGTH, PAD_WIDTH)
    addQuad(tfr, tfl, bfl, bfr, { x = f.x, y = f.y, z = 0 }, PAD_WIDTH, PAD_THICKNESS)
    addQuad(tbl, tbr, bbr, bbl, { x = -f.x, y = -f.y, z = 0 }, PAD_WIDTH, PAD_THICKNESS)
    addQuad(tbr, tfr, bfr, bbr, { x = r.x, y = r.y, z = 0 }, PAD_LENGTH, PAD_THICKNESS)
    addQuad(tfl, tbl, bbl, bfl, { x = -r.x, y = -r.y, z = 0 }, PAD_LENGTH, PAD_THICKNESS)
    return sub
end

local function createPadMesh(padSpec)
    if type(createObject) ~= "function" then return nil, "pad_candidate_unavailable" end
    local materialName = ensurePadMaterial()
    if not materialName then return nil, "pad_candidate_unavailable" end
    local ok, obj = pcall(createObject, "ProceduralMesh")
    if not ok or not obj then return nil, "pad_candidate_unavailable" end
    obj.canSave = false
    local regOk, regRes = pcall(function() return obj:registerObject("") end)
    local exists = regOk and regRes ~= false and (type(simObjectExists) ~= "function" or simObjectExists(obj))
    if not exists then
        pcall(function() obj:delete() end)
        return nil, "pad_candidate_unavailable"
    end
    local submesh = buildPadSubmesh(padSpec, materialName)
    local built, buildRes = pcall(function()
        local meshRes = obj:createMesh({ { submesh } })
        if meshRes == false then return false end
        obj:setPosition(vec3(padSpec.cx, padSpec.cy, padSpec.topZ))
        return true
    end)
    if not built or buildRes == false then
        pcall(function() obj:delete() end)
        return nil, "pad_candidate_unavailable"
    end
    if scenetree and type(scenetree.findObject) == "function" then
        local groupOk, missionGroup = pcall(scenetree.findObject, "MissionGroup")
        if groupOk and missionGroup and type(missionGroup.addObject) == "function" then
            pcall(function() missionGroup:addObject(obj) end)
        end
    end
    if be and type(be.reloadCollision) == "function" then
        local reloadOk, reloadRes = pcall(function() return be:reloadCollision() end)
        if not reloadOk or reloadRes == false then
            pcall(function() obj:delete() end)
            pcall(function() be:reloadCollision() end)
            return nil, "pad_candidate_unavailable"
        end
    end
    return obj
end

local function reservePadPoints(route, offsetX, poolSize, padSpec, maxPoolSize)
    maxPoolSize = maxPoolSize or DEFAULT_PROP_POOL_SIZE_MAX
    if type(route) ~= "table" or type(route.samples) ~= "table" or #route.samples < 2
        or type(route.start) ~= "table" or type(route.forward) ~= "table"
        or (offsetX ~= 0 and offsetX ~= 2600) or not finiteNumber(poolSize)
        or poolSize < 1 or poolSize > maxPoolSize or poolSize % 1 ~= 0 then
        return nil, "pad_route_invalid"
    end
    local spec, specErr = padSpec, nil
    if not spec then
        spec, specErr = choosePadSpec(route, offsetX)
        if not spec then return nil, specErr or "pad_candidate_unavailable" end
    end
    local bounds = spec.bounds or arenaBounds(offsetX)
    local stepAlong = ROCK_HALF_LENGTH * 2 + PAD_GAP
    local stepAcross = ROCK_HALF_WIDTH * 2 + PAD_GAP
    local probes = { { 0, 0 }, { ROCK_HALF_LENGTH, ROCK_HALF_WIDTH },
        { ROCK_HALF_LENGTH, -ROCK_HALF_WIDTH }, { -ROCK_HALF_LENGTH, ROCK_HALF_WIDTH },
        { -ROCK_HALF_LENGTH, -ROCK_HALF_WIDTH } }
    local row = {}
    for index = 1, poolSize do
        local col = (index - 1) % PAD_GRID_COLS
        local gridRow = math.floor((index - 1) / PAD_GRID_COLS)
        if gridRow >= PAD_GRID_ROWS then return nil, "pad_candidate_unavailable" end
        local alongOffset = (col - (PAD_GRID_COLS - 1) * 0.5) * stepAlong
        local acrossOffset = (gridRow - (PAD_GRID_ROWS - 1) * 0.5) * stepAcross
        local x = spec.cx + spec.forward.x * alongOffset + spec.right.x * acrossOffset
        local y = spec.cy + spec.forward.y * alongOffset + spec.right.y * acrossOffset
        local heights = {}
        for _, probe in ipairs(probes) do
            local px = x + spec.forward.x * probe[1] + spec.right.x * probe[2]
            local py = y + spec.forward.y * probe[1] + spec.right.y * probe[2]
            if px < bounds.minX or px > bounds.maxX or py < bounds.minY or py > bounds.maxY then
                return nil, "pad_candidate_unavailable"
            end
            local ok, height = pcall(function()
                return be:getSurfaceHeightBelow(vec3(px, py, spec.topZ + 5))
            end)
            if not ok then return nil, "pad_surface_query_failed" end
            if not finiteNumber(height) or height < bounds.minZ
                or height + ROCK_HALF_HEIGHT * 2 > bounds.maxZ
                or math.abs(height - spec.topZ) > PAD_SURFACE_TOLERANCE then
                return nil, "pad_candidate_unavailable"
            end
            heights[#heights + 1] = height
        end
        local low, high = math.huge, -math.huge
        for _, height in ipairs(heights) do
            low, high = math.min(low, height), math.max(high, height)
        end
        if high - low > PAD_SURFACE_TOLERANCE then return nil, "pad_candidate_unavailable" end
        row[index] = { x = x, y = y, surfaceZ = heights[1], z = heights[1] + ROCK_HALF_HEIGHT + 0.1 }
    end
    return row
end

-- ==== Pool runtime update loop ====
local function updatePropsImpl(state)
    local old = current
    if not old then return false, status("track_unavailable") end
    pollRetiredProps(old)
    if type(state) ~= "table" or not old.ready or state.sessionId ~= old.sessionId or
        state.trackId ~= old.trackId then
        if old.props and #old.props > 0 then cleanupProps() end
        return false, status("track_unavailable")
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
        propFailure(old, "prop_pool_plan_invalid", old.poolPlanDiagnostic)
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
    if old.propsFailed then return false, old.propFailure or status("prop_pool_failed") end
    if not pollRetiredProps(old) then
        return false, diagnostic("prop_sync_pending", { reason = "retired_prop_cleanup_pending" })
    end
    local declaredPoolSize = tonumber(state.propPoolSize)
    if not finiteNumber(declaredPoolSize) or declaredPoolSize < 1 or declaredPoolSize > maxPoolSize
        or expectedPoolSize < 1 then
        propFailure(old, "prop_pool_size_invalid", { expected = maxPoolSize, actual = declaredPoolSize })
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
            return false, diagnostic("prop_sync_pending", { reason = "replacement_object_removal_pending",
                vid = type(missingSlots) == "table" and missingSlots.vid or nil,
                index = type(missingSlots) == "table" and missingSlots.index or nil,
                slot = type(missingSlots) == "table" and missingSlots.index or nil,
                generation = type(missingSlots) == "table" and missingSlots.generation or nil,
                stage = type(missingSlots) == "table" and missingSlots.reason or nil })
        end
        propFailure(old, planError, { expected = expectedPoolSize, actual = #old.props,
            phase = state.phase, vid = type(missingSlots) == "table" and missingSlots.vid or nil })
        cleanupProps()
        return false, old.propFailure
    end
    local allPoints, inclineError = inclineSpawnPoints(old.route, old.propProfile, declaredPoolSize, maxPoolSize)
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
        propFailure(old, inclineCodes[inclineError] or "prop_incline_unavailable", {
            reason = inclineError, sampleCount = old.route and old.route.samples and #old.route.samples or 0,
            trackLength = old.route and old.route.length or nil,
        })
        cleanupProps()
        return false, old.propFailure
    end
    if #missingSlots > 0 and not old.propsFailed then
        local allPads, padError = old.reservedPads, nil
        if type(allPads) ~= "table" or #allPads ~= declaredPoolSize then
            allPads, padError = reservePadPoints(old.route, old.offsetX, declaredPoolSize, old.padSpec, maxPoolSize)
        end
        if not allPads then
            local now = GetCurrentTimeMillis()
            old.padWaitStartedAt = old.padWaitStartedAt or now
            if #old.props == 0 and now - old.padWaitStartedAt < PROP_COLLISION_WAIT_MS then
                return false, diagnostic("prop_sync_pending", { phase = state.phase,
                    reason = "pad_geometry_not_ready", stage = padError, poolSize = declaredPoolSize })
            end
            propFailure(old, padError, { phase = state.phase, reason = padError,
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
                propFailure(old, "prop_pad_index_invalid", { index = item.index })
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
            propFailure(old, code, { error = not playerVehicleOk and "getPlayerVehicle failed" or nil })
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
            return false, diagnostic("prop_sync_pending", { reason = "collision_not_ready" })
        end
        local surfaces = {}
        for i, point in ipairs(points) do
            local pointContext = { index = i, x = point.x, y = point.y, z = point.z }
            local surfaceOk, surface = pcall(function()
                return be:getSurfaceHeightBelow(vec3(point.x, point.y, point.z + 5))
            end)
            if not surfaceOk then
                pointContext.error = boundedError(surface)
                propFailure(old, "prop_surface_query_failed", pointContext)
                break
            end
            if type(surface) ~= "number" or surface ~= surface or surface == math.huge or surface == -math.huge then
                pointContext.valueType, pointContext.value = type(surface), boundedError(surface)
                propFailure(old, "prop_surface_height_invalid", pointContext)
                break
            end
            local surfaceDelta = surface - point.z
            if math.abs(surfaceDelta) > 2 then
                if now < collisionDeadline then
                    old.collisionNextPollAt = math.min(now + PROP_COLLISION_POLL_MS, collisionDeadline)
                    old.spawningProps = false
                    return false, diagnostic("prop_sync_pending", { reason = "collision_not_ready", index = i })
                end
                old.collisionWaitStartedAt, old.collisionNextPollAt = nil, nil
                pointContext.expected, pointContext.actual, pointContext.delta = point.z, surface, surfaceDelta
                propFailure(old, "prop_surface_height_mismatch", pointContext)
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
                pointContext.error = boundedError(opt)
                propFailure(old, "prop_transform_failed", pointContext)
                break
            end
            local object, spawnCode, spawnError = spawnProp(model, opt)
            if not object then
                pointContext.model, pointContext.config, pointContext.error = model, config, spawnError
                propFailure(old, spawnCode, pointContext)
                break
            end
            -- Own the exact object before any fallible post-spawn operation so cleanup can always
            -- remove it, including when the initial VE freeze command fails.
            local idOk, vid = pcall(function() return object:getID() end)
            if not idOk or not usableVehicleID(vid) then
                old.props[#old.props + 1] = { vid = vid, object = object, model = model, config = config }
                propFailure(old, idOk and "prop_vid_invalid" or "prop_vid_unavailable", {
                    index = i, valueType = type(vid), error = not idOk and boundedError(vid) or nil,
                })
                cleanupError("track spawned prop", idOk and "invalid object id" or vid)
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
            propFailure(old, "prop_player_vehicle_changed", {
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
                propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props })
            end
            return false, old.propFailure
        end
    end
    local reconciled, reconcileCode = reconcileOwnedPool(old, assignedPlan, localID, false)
    if not reconciled then
        propFailure(old, reconcileCode, { expected = expectedPoolSize, actual = #old.props })
        cleanupProps()
        return false, old.propFailure
    end
    if isPreparationPhase(state) then
        local wasReady = old.propsReady == true
        old.propsReady = false
        if #old.props ~= expectedPoolSize then
            propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props, phase = state.phase })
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
                local code = identityFailureCode(identity)
                propFailure(old, code, { vid = entry.vid, phase = state.phase })
                cleanupProps()
                return false, old.propFailure
            else
                local stable, stableCode = stableOnPad(entry, object, GetCurrentTimeMillis())
                if not stable then
                    if wasReady then
                        propFailure(old, "prop_pad_departed", { vid = entry.vid,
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
                        propFailure(old, stableCode, { vid = entry.vid, index = entry.poolIndex, slot = entry.poolIndex,
                            generation = entry.slotGeneration, phase = state.phase })
                        cleanupProps()
                        return false, old.propFailure
                    end
                end
            end
        end
        if not allConfirmed then
            return false, diagnostic("prop_sync_pending", {
                reason = pendingReason or "pool_confirmation_pending",
                vid = pendingVID, index = pendingSlot, slot = pendingSlot, generation = pendingGeneration,
                phase = state.phase,
            })
        end
        old.propsReady = true
    elseif state.phase == "ACTIVE" and not old.propsReleased then
        if #old.props ~= expectedPoolSize then
            propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props, phase = state.phase })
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
                    propFailure(old, "prop_registration_lost_after_release", {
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
                local code = identityFailureCode(identity)
                propFailure(old, code, { vid = entry.vid, phase = state.phase })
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
                        propFailure(old, stableCode, { vid = entry.vid, index = entry.poolIndex, slot = entry.poolIndex,
                            generation = entry.slotGeneration, phase = state.phase })
                        cleanupProps()
                        return false, old.propFailure
                    end
                end
            end
        end
        if not allConfirmed then
            return false, diagnostic("prop_sync_pending", {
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
            propFailure(old, "prop_release_interval_invalid", { actual = state.releaseInterval })
            cleanupProps()
            return false, old.propFailure
        end
        for _, entry in ipairs(old.props) do
            if entry.releaseAckRejected then
                propFailure(old, "prop_release_ack_identity_invalid", { vid = entry.vid, phase = state.phase })
                cleanupProps()
                return false, old.propFailure
            end
            if entry.status == "RESETTING" then
                local resetOK, resetCode, detail = progressPropCycleReset(old, entry, now)
                if resetOK == false then
                    local context = resetDiagnostic(entry)
                    context.phase, context.detail = state.phase, detail
                    propFailure(old, resetCode, context)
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
                    propFailure(old, "prop_pad_departed", { vid = entry.vid,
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
                    propFailure(old, releaseCode, { vid = entry.vid, phase = state.phase, detail = detail })
                    cleanupProps()
                    return false, old.propFailure
                end
                entry.releaseQueuedAtMs = now
                entry.status = "RELEASING"
                releasePending, pendingVID = true, pendingVID or entry.vid
            elseif entry.status == "RELEASING" and not entry.releaseAck then
                if now - (entry.releaseQueuedAtMs or now) >= RELEASE_ACK_TIMEOUT_MS then
                    propFailure(old, "prop_release_ack_timeout", { vid = entry.vid, phase = state.phase })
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
            return false, diagnostic("prop_sync_pending", context)
        end
        old.propsReleased = poolInitiallyReleased(old)
        if old.propsReleased then old.propsHealthCheckAtMs = old.propsHealthCheckAtMs
            or (now + PROP_HEALTH_INTERVAL_MS) end
    elseif state.phase == "ACTIVE" and old.propsReleased then
        local now = GetCurrentTimeMillis()
        if not old.propsHealthCheckAtMs or now >= old.propsHealthCheckAtMs then
            old.propsHealthCheckAtMs = now + PROP_HEALTH_INTERVAL_MS
            if #old.props ~= expectedPoolSize then
                propFailure(old, "prop_pool_incomplete", { expected = expectedPoolSize, actual = #old.props, phase = state.phase })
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
                    return false, diagnostic("prop_sync_pending", {
                        reason = "network_registration_pending", vid = entry.vid, index = entry.poolIndex,
                        slot = entry.poolIndex,
                        generation = entry.slotGeneration, phase = state.phase,
                    })
                end
                if not object or not registry or registry.isLocal ~= true
                    or registry.type ~= beamjoy_vehicles.TYPES.PROP or registry.veh ~= entry.object then
                    propFailure(old, identityFailureCode(identity or "prop_registration_locality_invalid"),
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
                    propFailure(old, identityFailureCode(identity), { vid = entry.vid, phase = state.phase })
                    cleanupProps()
                    return false, old.propFailure
                end
                if not ok then
                    propFailure(old, "prop_position_query_failed", { vid = entry.vid, phase = state.phase })
                    cleanupProps()
                    return false, old.propFailure
                end
                if not pos then
                    propFailure(old, "prop_position_unavailable", { vid = entry.vid, phase = state.phase })
                    cleanupProps()
                    return false, old.propFailure
                end
                if not finiteNumber(pos.x) or not finiteNumber(pos.y) or not finiteNumber(pos.z) then
                    propFailure(old, "prop_position_invalid", { vid = entry.vid, phase = state.phase })
                    cleanupProps()
                    return false, old.propFailure
                end
                local speed = frozenVelocity(object)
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
    return old.propsReady == true, old.propsReady and nil or status("prop_sync_pending")
end

-- ==== Route spline and vehicle placement ====
local function buildLinearRoute(trackData)
    if type(trackData) ~= "table" or type(trackData.length) ~= "number" or trackData.length <= 0
        or type(trackData.subTrackPositions) ~= "table" or type(trackData.subPieces) ~= "table"
        or #trackData.subTrackPositions ~= 1 or #trackData.subPieces ~= 1 then
        return nil
    end
    local start = trackData.subTrackPositions[1]
    local pieces = trackData.subPieces[1]
    if type(start) ~= "table" or type(start.x) ~= "number" or type(start.y) ~= "number"
        or type(start.z) ~= "number" or type(start.hdg) ~= "number" or type(pieces) ~= "table" then
        return nil
    end
    if type(pieces[1]) ~= "table" or pieces[1].piece ~= "init" or not pieces[2]
        or pieces[2].piece ~= "freeForward" then return nil end
    for _, piece in ipairs(pieces) do
        if type(piece) ~= "table" then return nil end
        if piece.piece ~= "init" and piece.piece ~= "freeForward" then return nil end
        if piece.piece == "freeForward" and (not tonumber(piece.length) or tonumber(piece.length) <= 0) then return nil end
    end
    -- Do not derive world coordinates from JSON's editor-space `length` or heading convention.
    -- The loaded spline builder below provides the actual world-space centerline.
    return true
end

local function routeFromBuilder(builder)
    if type(builder.getSegmentInfo) ~= "function" or type(builder.getEndOfTrack) ~= "function" then return nil end
    local first = builder.getSegmentInfo(2)
    local last = builder.getEndOfTrack()
    if type(first) ~= "table" or type(last) ~= "table"
        or type(first.points) ~= "table" or #first.points < 2
        or type(last.points) ~= "table" or #last.points == 0 then
        return nil
    end
    -- segment.origin/position are UNSCALED editor coordinates, NOT world coordinates.
    -- The mesh and Track Builder's positionVehicle use points/markerInfo instead.
    -- Live Bumps: segment origin (50,-50,250), actual surface (200,-200,249.8).
    local startPoint, finishPoint = first.points[1], last.points[#last.points]
    local start, firstEnd, finishBase = startPoint.position, first.points[#first.points].position, finishPoint.position
    if not start or not firstEnd or not finishBase then return nil end
    local dx, dy = tonumber(firstEnd.x) - tonumber(start.x), tonumber(firstEnd.y) - tonumber(start.y)
    local firstLength = math.sqrt(dx * dx + dy * dy)
    if firstLength < 0.1 then return nil end
    local forwardX, forwardY = dx / firstLength, dy / firstLength
    local endDx, endDy = tonumber(finishBase.x) - tonumber(start.x), tonumber(finishBase.y) - tonumber(start.y)
    local routeLength = endDx * forwardX + endDy * forwardY
    local lateralDrift = math.abs(endDx * forwardY - endDy * forwardX)
    if routeLength < 10 or lateralDrift > 1 then return nil end
    local startOffset = tonumber(startPoint.zOffset) or 0
    local finishOffset = tonumber(finishPoint.zOffset) or 0
    local startWidth = tonumber(startPoint.width) or 10
    local finishWidth = tonumber(finishPoint.width) or startWidth
    local samples = {}
    local lastIndex = tonumber(last.index)
    if not lastIndex or lastIndex < 2 or lastIndex > 4096 then return nil end
    for i = 2, lastIndex do
        local segment = builder.getSegmentInfo(i)
        for _, point in ipairs(segment and segment.points or {}) do
            local p = point.position
            if p then
                local progress = (tonumber(p.x) - tonumber(start.x)) * forwardX
                    + (tonumber(p.y) - tonumber(start.y)) * forwardY
                if #samples == 0 or progress > samples[#samples].progress + 0.001 then
                    samples[#samples + 1] = {
                        progress = progress,
                        z = tonumber(p.z) + (tonumber(point.zOffset) or 0),
                        width = tonumber(point.width) or startWidth,
                    }
                end
            end
        end
    end
    if #samples < 2 then return nil end
    return {
        start = { x = tonumber(start.x), y = tonumber(start.y), z = tonumber(start.z) + startOffset },
        finish = {
            x = tonumber(finishBase.x),
            y = tonumber(finishBase.y),
            z = tonumber(finishBase.z) + finishOffset,
        },
        forward = { x = forwardX, y = forwardY },
        width = startWidth,
        finishWidth = finishWidth,
        length = routeLength,
        samples = samples,
    }
end

local function applyLayout(route, layout)
    if layout == nil then return true end
    if type(layout) ~= "table" or type(layout.spawns) ~= "table" or #layout.spawns < 1 then return false end
    local spawns = {}
    for _, point in ipairs(layout.spawns) do
        if type(point) ~= "table" or not finiteNumber(point.x) or not finiteNumber(point.y) or not finiteNumber(point.z) then return false end
        local dx, dy = point.x - route.start.x, point.y - route.start.y
        local progress = dx * route.forward.x + dy * route.forward.y
        local lateral = math.abs(dx * route.forward.y - dy * route.forward.x)
        if progress < 0 or progress > route.length or lateral > route.width / 2 - 1 then return false end
        spawns[#spawns + 1] = { x = point.x, y = point.y, z = point.z }
    end
    local finish = layout.finish
    if type(finish) ~= "table" or not finiteNumber(finish.x) or not finiteNumber(finish.y) or not finiteNumber(finish.z)
        or not finiteNumber(finish.width) or finish.width <= 0 or not finiteNumber(finish.height) or finish.height <= 0 then
        return false
    end
    local dx, dy = finish.x - route.finish.x, finish.y - route.finish.y
    -- Reject a stale layout if someone moves/changes the track in the editor.
    if dx * dx + dy * dy > 25 or math.abs(finish.z - route.finish.z) > 2 then return false end
    route.spawns = spawns
    route.finish = { x = finish.x, y = finish.y, z = finish.z }
    route.finishWidth, route.finishHeight = finish.width, finish.height
    route.finishProgress = (finish.x - route.start.x) * route.forward.x + (finish.y - route.start.y) * route.forward.y
    return true
end

-- ==== Vehicle placement, finish detection & lifecycle API ====
local function ownPlayerName()
    local ok, name = pcall(function() return MPConfig.getNickname() end)
    return ok and type(name) == "string" and name or nil
end

function M.placeForRound(state)
    if not M.isTrackReady(state) or not state.round then
        return false, status("track_unavailable")
    end
    if placement then
        if placement.sessionId == state.sessionId and placement.round == state.round
            and placement.epoch == tonumber(state.epoch) then
            local objectOk, object = pcall(function() return be:getObjectByID(placement.vid) end)
            local own = beamjoy_vehicles.getVehicle(placement.vid, true)
            if not objectOk or object ~= placement.vehicle or not own or own.isLocal ~= true or own.veh ~= object then
                return false, status("vehicle_unavailable")
            end
            if not placement.holdAck then
                if GetCurrentTimeMillis() >= placement.holdDeadlineAtMs then
                    return false, status("participant_hold_timeout")
                end
                return false, status("participant_hold_pending")
            end
            if placement.vehicle.froze ~= "1" then return false, status("participant_hold_pending") end
            local speed = frozenVelocity(placement.vehicle)
            if speed == nil or speed > 0.05 then return false, status("participant_hold_pending") end
            if not placement.placed then
                local now = GetCurrentTimeMillis()
                if now >= (placement.nextMoveAt or 0) then
                    placement.nextMoveAt = now + RETURN_MOVE_INTERVAL_MS
                    local moved, result = pcall(beamjoy_vehicles.setVehiclePositionRotation, placement.vehicle,
                        placement.startPosition, placement.startDirection, placement.startUp, { cling = false })
                    if not moved or result == false then
                        cleanupError("start placement", result)
                        return false, status("spawn_failed")
                    end
                end
                local got, pos = pcall(function() return placement.vehicle:getPosition() end)
                if not got or not pos then return false, status("start_placement_pending") end
                local dx, dy, dz = pos.x - placement.startPosition.x, pos.y - placement.startPosition.y,
                    pos.z - placement.startPosition.z
                if dx * dx + dy * dy + dz * dz > 1 then return false, status("start_placement_pending") end
                placement.placed = true
                placement.nextMoveAt = nil
            end
            return true
        end
        return false, status("return_pending")
    end
    local selfName = ownPlayerName()
    local slot
    for _, participant in ipairs(state.participants or {}) do
        if participant.playerName == selfName then slot = participant.startSlot; break end
    end
    local startCount = state.startCount
    if type(slot) ~= "number" or type(startCount) ~= "number" or slot < 1 or slot > startCount then
        return false, status("spawn_failed")
    end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.veh.jbeam == beamjoy_vehicles.WALKING or
        own.type == beamjoy_vehicles.TYPES.PROP then
        return false, status("vehicle_unavailable")
    end
    local route = current.route
    local registered = beamjoy_vehicles.getVehicle(own.vid, true)
    if not registered or registered.isLocal ~= true or registered.veh ~= own.veh then
        return false, status("vehicle_unavailable")
    end
    local fixedSpawn = route.spawns and route.spawns[slot]
    if route.spawns and (not fixedSpawn or startCount > #route.spawns) then
        return false, status("spawn_failed")
    end
    local row = math.floor((slot - 1) / 4)
    local participantsInRow = math.min(4, startCount - row * 4)
    local lane = (slot - row * 4) - (participantsInRow + 1) / 2
    -- BeamNG's spline heading zero points along +Y; derive the right-hand side from
    -- the actual first segment and center every occupied grid row (including solo).
    local lateralX, lateralY = route.forward.y, -route.forward.x
    local progress = fixedSpawn and ((fixedSpawn.x - route.start.x) * route.forward.x
        + (fixedSpawn.y - route.start.y) * route.forward.y) or (3 + row * 5)
    local a, b
    for i = 2, #route.samples do
        if route.samples[i].progress >= progress then
            a, b = route.samples[i - 1], route.samples[i]
            break
        end
    end
    if not a or not b then return false, status("spawn_failed") end
    local fraction = (progress - a.progress) / (b.progress - a.progress)
    local height = a.z + (b.z - a.z) * fraction
    if fixedSpawn and math.abs(fixedSpawn.z - height) > 2 then return false, status("spawn_failed") end
    local width = a.width + (b.width - a.width) * fraction
    local spacing = math.min(2.5, math.max(0, width - 3) / math.max(1, participantsInRow - 1))
    local pos = vec3(
        route.start.x + route.forward.x * progress + lateralX * lane * spacing,
        route.start.y + route.forward.y * progress + lateralY * lane * spacing,
        height + 1
    )
    if fixedSpawn then pos = vec3(fixedSpawn.x, fixedSpawn.y, height + 1) end
    -- A missing/wrong collision surface must not drop the player from the sky again.
    local surface = be:getSurfaceHeightBelow(vec3(pos.x, pos.y, height + 5))
    if type(surface) ~= "number" or surface ~= surface or math.abs(surface - height) > 2 then
        return false, status("spawn_failed")
    end
    pos.z = surface + 1
    local slope = (b.z - a.z) / (b.progress - a.progress)
    local dir = vec3(route.forward.x, route.forward.y, slope)
    local up = vec3(-route.forward.x * slope, -route.forward.y * slope, 1)
    local poseOk, savedPosition, direction, savedUp =
        pcall(beamjoy_vehicles.getVehiclePositionRotation, own.veh)
    if not poseOk or not savedPosition or not direction or not savedUp then
        return false, status("vehicle_unavailable")
    end
    nextParticipantHoldToken = nextParticipantHoldToken + 1
    local token = nextParticipantHoldToken
    placement = {
        sessionId = state.sessionId, round = state.round, vid = own.vid, vehicle = own.veh,
        position = savedPosition, direction = direction, up = savedUp,
        epoch = tonumber(state.epoch), startPosition = pos, startDirection = dir, startUp = up, holdToken = token,
        holdDeadlineAtMs = GetCurrentTimeMillis() + PARTICIPANT_HOLD_TIMEOUT_MS,
    }
    local callback = string.format("beamjoy_avalanche.onParticipantHoldAck(%d, %d, %d, %d, %q)",
        own.vid, token, state.round, placement.epoch, placement.sessionId)
    local queued, err = pcall(function()
        own.veh:queueLuaCommand("controller.setFreeze(1); obj:queueGameEngineLua(" .. string.format("%q", callback) .. ")")
    end)
    if not queued then
        cleanupError("participant hold", err)
        return false, status("participant_hold_command_failed")
    end
    own.veh.froze = "1"
    if placement.holdAck then return M.placeForRound(state) end
    return false, status("participant_hold_pending")
end

function M.onParticipantHoldAck(vehicleId, token, round, epoch, sessionId)
    local pose = placement
    if not pose or tonumber(vehicleId) ~= tonumber(pose.vid) or tonumber(token) ~= pose.holdToken
        or tonumber(round) ~= tonumber(pose.round) or tonumber(epoch) ~= pose.epoch
        or sessionId ~= pose.sessionId then return false end
    local objectOk, object = pcall(function() return be:getObjectByID(pose.vid) end)
    local own = beamjoy_vehicles.getVehicle(pose.vid, true)
    if not objectOk or object ~= pose.vehicle or not own or own.isLocal ~= true or own.veh ~= object then return false end
    pose.holdAck = true
    return true
end

function M.releaseParticipantHold(state)
    local pose = placement
    if not pose or not state or state.phase ~= "ACTIVE" or pose.sessionId ~= state.sessionId
        or tonumber(pose.round) ~= tonumber(state.round) or pose.epoch ~= tonumber(state.epoch) then return false end
    local objectOk, object = pcall(function() return be:getObjectByID(pose.vid) end)
    local own = beamjoy_vehicles.getVehicle(pose.vid, true)
    if not objectOk or object ~= pose.vehicle or not own or own.isLocal ~= true or own.veh ~= object then return false end
    if pose.vehicle.froze == "1" then
        local ok, err = pcall(beamjoy_vehicles.setFreeze, pose.vid, false)
        if not ok then cleanupError("release participant hold", err); return false end
    end
    return pose.vehicle.froze == "0"
end

function M.hasPendingReturn(state)
    return placement ~= nil and (not state or
        (placement.sessionId == state.sessionId and placement.round == state.round))
end

function M.abandonReturn()
    if placement then pcall(beamjoy_vehicles.setFreeze, placement.vid, false) end
    placement = nil
end

function M.isReturnVehicleGone()
    if not placement then return true end
    local ok, vehicle = pcall(function() return be:getObjectByID(placement.vid) end)
    local own = beamjoy_vehicles.getVehicle(placement.vid, true)
    return ok and vehicle ~= placement.vehicle and (not own or own.veh ~= placement.vehicle)
end

local function atSavedPose(pose)
    local ok, position, direction, up =
        pcall(beamjoy_vehicles.getVehiclePositionRotation, pose.vehicle)
    if not ok or not position or not direction or not up then return false end
    local function dot(a, b)
        return a.x * b.x + a.y * b.y + a.z * b.z
    end
    local dx, dy, dz = position.x - pose.position.x, position.y - pose.position.y, position.z - pose.position.z
    return dx * dx + dy * dy + dz * dz <= 1
        and dot(direction, pose.direction) >= 0.999 and dot(up, pose.up) >= 0.999
end

-- With no round specified, finish the outstanding placement before releasing
-- its geometry. A RESULTS snapshot can ask about a different, unplaced round.
function M.returnToSavedPosition(state)
    if not M.hasPendingReturn(state) then return true end
    local pose = placement
    local objectOk, object = pcall(function() return be:getObjectByID(pose.vid) end)
    local own = beamjoy_vehicles.getVehicle(pose.vid, true)
    if not objectOk or object ~= pose.vehicle or not own or own.isLocal ~= true or own.veh ~= object then
        return false, status("return_vehicle_unavailable")
    end
    if atSavedPose(pose) then
        if pose.vehicle.froze == "1" then
            local thawed, err = pcall(beamjoy_vehicles.setFreeze, pose.vid, false)
            if not thawed then cleanupError("release participant hold", err); return false, status("return_failed") end
        end
        placement = nil
        return true
    end
    local now = GetCurrentTimeMillis()
    if now < (pose.nextMoveAt or 0) then return false, status("return_pending") end
    pose.nextMoveAt = now + RETURN_MOVE_INTERVAL_MS
    local ok, result = pcall(beamjoy_vehicles.setVehiclePositionRotation,
        pose.vehicle, pose.position, pose.direction, pose.up, { cling = false })
    if not ok or result == false then
        cleanupError("return to saved position", result)
        return false, status("return_failed")
    end
    -- v2.0.1 returns nil. Confirm the live pose, then retry the command at a
    -- bounded interval if the engine has yet to apply it.
    if not atSavedPose(pose) then return false, status("return_pending") end
    if pose.vehicle.froze == "1" then
        local thawed, err = pcall(beamjoy_vehicles.setFreeze, pose.vid, false)
        if not thawed then cleanupError("release participant hold", err); return false, status("return_failed") end
    end
    placement = nil
    return true
end

function M.crossedFinish()
    if not current or not current.route or not current.ready then return false end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.type == beamjoy_vehicles.TYPES.PROP then return false end
    local ok, pos = pcall(function() return own.veh:getPosition() end)
    if not ok or not pos then return false end
    pos = vec3(pos)
    local route = current.route
    local dx, dy = pos.x - route.finish.x, pos.y - route.finish.y
    local progress = (pos.x - route.start.x) * route.forward.x + (pos.y - route.start.y) * route.forward.y
    local lateral = math.abs(dx * route.forward.y - dy * route.forward.x)
    return progress >= (route.finishProgress or route.length - 3) and progress <= route.length + 5
        and lateral <= route.finishWidth / 2 + 2
        and math.abs(pos.z - route.finish.z) <= (route.finishHeight or 25)
end
function M.getProgressSnapshot()
    if not current or not current.route or not current.ready then return nil end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.veh.jbeam == beamjoy_vehicles.WALKING
        or own.type == beamjoy_vehicles.TYPES.PROP then return nil end
    local ok, pos = pcall(function() return own.veh:getPosition() end)
    if not ok or not pos then return nil end
    local route = current.route
    local finishLine = route.finishProgress or route.length
    if not finiteNumber(finishLine) or finishLine <= 0
        or type(route.start) ~= "table" or type(route.forward) ~= "table"
        or not finiteNumber(route.start.x) or not finiteNumber(route.start.y)
        or not finiteNumber(route.forward.x) or not finiteNumber(route.forward.y) then
        return nil
    end
    local px, py = tonumber(pos.x), tonumber(pos.y)
    if not finiteNumber(px) or not finiteNumber(py) then return nil end
    local raw = (px - route.start.x) * route.forward.x + (py - route.start.y) * route.forward.y
    if not finiteNumber(raw) then return nil end
    return {
        progress = math.max(0, math.min(1, raw / finishLine)),
        distanceToFinish = math.max(0, finishLine - raw),
    }
end
function M.stop()
    activeDiagnosticScopeKey = nil
    clearPendingSince()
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
local function updateProps(state)
    local input = type(state) == "table" and state or {}
    local scope = {
        sessionId = input.sessionId,
        round = input.round,
        epoch = input.epoch,
        poolGeneration = input.poolGeneration or input.generation,
    }
    local scopeKey = diagnosticKey(scope.sessionId, scope.round, scope.epoch, scope.poolGeneration)
    if activeDiagnosticScopeKey ~= scopeKey then clearPendingSince() end
    activeDiagnosticScopeKey, activeDiagnosticScope = scopeKey, scope
    local ok, result = updatePropsImpl(input)
    if ok ~= false or type(result) ~= "table" or result.code ~= "prop_sync_pending" then
        clearPendingSince(scopeKey)
    end
    activeDiagnosticScope = nil
    return ok, result
end
function M.updateProps(state)
    return updateProps(type(state) == "table" and state or {})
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
local function prefabTriggersMatch(id, offsetX)
    local expected = resetTriggers[id]
    if not expected then return false end
    for i, point in ipairs(expected) do
        local name = i == 1 and "avalancheResetTrigger" or "avalancheResetTrigger1"
        local child = scenetree.findObject(name)
        local pos = child and child:getPosition()
        if not pos or not finiteNumber(pos.x) or not finiteNumber(pos.y) or not finiteNumber(pos.z) or math.abs(pos.x - point[1] - offsetX) > 1
            or math.abs(pos.y - point[2]) > 1 or math.abs(pos.z - point[3]) > 1 then return false end
    end
    return true
end

function M.apply(state)
    local id = type(state) == "table" and state.active and state.trackId
    local session = type(state) == "table" and state.sessionId
    if current then
        if not M.isTrackReady(state) then return false, status("cleanup_failed") end
        current.round = state.round
        if type(state.propProfiles) == "table" and type(state.propProfiles[state.trackId]) == "table" then
            current.propProfile = state.propProfiles[state.trackId]
        end
        current.propGhostSec = tonumber(state.propGhostSec) or 3
        return true
    end
    local offsetX = state.offsetX
    if offsetX ~= 0 and offsetX ~= 2600 then return false, status("unsupported_track_geometry") end
    if type(id) ~= "string" or #id < 1 or #id > 64 or id:find("..", 1, true)
        or id:find("/", 1, true) or id:find("\\", 1, true) or not id:match("^[A-Za-z0-9 _%-]+$") then
        return false, status("invalid_track_id")
    end
    local trackName = "beamjoy-avalanche-" .. tostring(session)
    local art = "art/" .. id
    local mapOk, map = pcall(function() return getCurrentLevelIdentifier and getCurrentLevelIdentifier() end)
    if not mapOk or type(map) ~= "string" or map == "" then return false, status("map_unavailable") end
    if type(state.map) ~= "string" or state.map == "" then return false, status("map_unavailable") end
    if state.map ~= map then return false, status("wrong_map") end
    local ok, trackData = pcall(jsonReadFile, art .. ".json")
    if not ok or not trackData then return false, status("content_unavailable") end
    if not buildLinearRoute(trackData) then return false, status("unsupported_track_geometry") end
    if offsetX ~= 0 then
        local layout = trackData.beamjoyLayout
        if type(layout) ~= "table" or type(layout.spawns) ~= "table" or type(layout.finish) ~= "table"
            or not finiteNumber(layout.finish.x) then return false, status("unsupported_track_geometry") end
        for _, spawn in ipairs(layout.spawns) do
            if type(spawn) ~= "table" or not finiteNumber(spawn.x) then return false, status("unsupported_track_geometry") end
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
        return false, status("builder_unavailable")
    end
    local profile = type(state.propProfiles) == "table" and state.propProfiles[id] or nil
    local record = { trackId = id, sessionId = session, trackName = trackName, builder = builder,
        offsetX = offsetX, round = state.round, epoch = state.epoch,
        propsEpoch = tonumber(state.epoch) or tonumber(state.round) or 0, propProfile = profile,
        propGhostSec = tonumber(state.propGhostSec) or 3 }
    current = record
    local loaded, result = pcall(builder.load, trackData, true, nil, nil, true, false)
    if not loaded or result == false then return false, status("track_load_failed") end
    local measured, route = pcall(routeFromBuilder, builder)
    record.route = measured and route or nil
    if not record.route then return false, status("unsupported_track_geometry") end
    if not applyLayout(record.route, trackData.beamjoyLayout) then
        return false, status("unsupported_track_geometry")
    end
    record.prefabSpawned = true
    local spawned, result = pcall(spawnPrefab, trackName, art .. ".prefab.json",
        tostring(offsetX) .. " 0 0", "0 0 1", "1 1 1")
    if not spawned or result == nil or result == false then return false, status("prefab_spawn_failed") end
    if offsetX ~= 0 then
        local checked, correct = pcall(prefabTriggersMatch, id, offsetX)
        if not checked or not correct then return false, status("prefab_spawn_failed") end
    end
    local padSpec, padErr = choosePadSpec(record.route, offsetX, id)
    if not padSpec then return false, status(padErr or "pad_candidate_unavailable") end
    local padMesh, meshErr = createPadMesh(padSpec)
    if not padMesh then return false, status(meshErr or "pad_candidate_unavailable") end
    record.padSpec = padSpec
    record.padMesh = padMesh
    record.ready = true
    return true
end
return M
