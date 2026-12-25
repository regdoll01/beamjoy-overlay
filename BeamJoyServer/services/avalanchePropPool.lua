local M = { dependencies = { "services_avalancheCatalog", "services_core", "services_players" } }

local propCatalog = require("services/avalancheCatalog")
local MAX_NATIVE_SPAWN_DIAGNOSTICS = 24
local function isCatalogModel(model)
    for _, entry in ipairs(propCatalog and propCatalog.entries or {}) do
        if entry.enabled == true and entry.model == model then return true end
    end
    return false
end
local function boundedDiagnosticValue(value, limit)
    local rendered = tostring(value):gsub("[%c]", " ")
    return rendered:sub(1, limit or 160)
end

local function isPoolPreparationPhase(session)
    return session.phase == "PREPARING" or session.phase == "COUNTDOWN"
end

function M.counts(session)
    local counts = { planned = 0, registered = 0, ready = 0, released = 0 }
    for _, item in ipairs(session and session.poolPlan or {}) do
        counts.planned = counts.planned + 1
        local status = item.status
        if status == "REGISTERED" or status == "HELD" or status == "RELEASE_SCHEDULED"
            or status == "RELEASE_COMMAND_APPLIED" then counts.registered = counts.registered + 1 end
        if status == "HELD" or status == "RELEASE_SCHEDULED"
            or status == "RELEASE_COMMAND_APPLIED" then counts.ready = counts.ready + 1 end
        if status == "RELEASE_COMMAND_APPLIED" then counts.released = counts.released + 1 end
    end
    return counts
end

local function logPropSlotEvent(event, session, playerID, item, vid, detail)
    if type(LogInfo) ~= "function" or not item then return end
    local generation = tonumber(item.generation) or 0
    if item.diagnosticGeneration ~= generation then
        item.diagnosticGeneration, item.diagnosticEvents = generation, {}
    end
    item.diagnosticEvents = item.diagnosticEvents or {}
    if item.diagnosticEvents[event] then return end
    item.diagnosticEvents[event] = true
    pcall(LogInfo, string.format("Avalanche prop event=%s session=%s round=%s epoch=%s owner=%s vid=%s slot=%s generation=%s%s",
        tostring(event), tostring(session and session.id), tostring(session and session.round),
        tostring(session and session.epoch), tostring(playerID), tostring(vid), tostring(item.index),
        tostring(generation), detail and (" " .. boundedDiagnosticValue(detail, 480)) or ""))
end

-- ==== Prop config resolution & spawn diagnostics ====
--- The native payload may identify the config through the selected JBeam part alone.
function M.resolvePropConfig(jbeam, vehData)
    if type(vehData) ~= "table" or type(vehData.vcf) ~= "table" or not propCatalog then return nil, false end
    local vcf = vehData.vcf
    if vcf.model ~= nil and vcf.model ~= jbeam then
        return nil, false
    end
    if vcf.mainPartName ~= nil and vcf.mainPartName ~= jbeam then
        local matchesCatalogMainPart = false
        for _, entry in ipairs(propCatalog.entries) do
            if entry.model == jbeam and entry.mainPartName == vcf.mainPartName then
                matchesCatalogMainPart = true
                break
            end
        end
        if not matchesCatalogMainPart then return nil, false end
    end
    local config
    for _, source in ipairs({ vehData, vcf }) do
        for _, field in ipairs({ "configName", "configurationName" }) do
            local namedConfig = source[field]
            if namedConfig ~= nil then
                if type(namedConfig) ~= "string" or namedConfig == "" then return nil, false end
                if config ~= nil and config ~= namedConfig then return nil, false end
                config = namedConfig
            end
        end
    end

    local parts = vcf.parts
    if parts ~= nil then
        if type(parts) ~= "table" then return nil, false end
        local partConfig, hasPart
        for _, entry in ipairs(propCatalog.entries) do
            if entry.model == jbeam and entry.partSlot then
                local selected = parts[entry.partSlot]
                if selected ~= nil then
                    hasPart = true
                    if type(selected) ~= "string" then return nil, false end
                    if selected == entry.partName then
                        if partConfig ~= nil then return nil, false end
                        partConfig = entry.config
                    end
                end
            end
        end
        if hasPart then
            if not partConfig or (config and config ~= partConfig) then return nil, false end
            config = partConfig
        end
    end
    if config and vcf.mainPartName ~= nil then
        local entry = propCatalog.find(jbeam, config)
        if not entry or vcf.mainPartName ~= (entry.mainPartName or jbeam) then return nil, false end
    end
    return config, config ~= nil
end

local function nativeSpawnDiagnosticFields(vehData)
    local data = type(vehData) == "table" and vehData or {}
    local vcf = type(data.vcf) == "table" and data.vcf or {}
    local parts = type(vcf.parts) == "table" and vcf.parts or {}
    local partsCount = 0
    for _ in pairs(parts) do partsCount = partsCount + 1 end
    return {
        jbm = boundedDiagnosticValue(data.jbm, 80),
        configName = boundedDiagnosticValue(data.configName, 80),
        configurationName = boundedDiagnosticValue(data.configurationName, 80),
        vcfModel = boundedDiagnosticValue(vcf.model, 80),
        vcfMainPartName = boundedDiagnosticValue(vcf.mainPartName, 80),
        vcfConfigName = boundedDiagnosticValue(vcf.configName, 80),
        vcfConfigurationName = boundedDiagnosticValue(vcf.configurationName, 80),
        partsRocks = boundedDiagnosticValue(parts.rocks, 40),
        partsSteelCoilType = boundedDiagnosticValue(parts.steel_coil_type, 40),
        partsCount = tostring(partsCount),
        vcfPartConfigFilename = boundedDiagnosticValue(vcf.partConfigFilename, 80),
    }
end

local function exactRejectedSpawnSlot(session, ownerID, vid, jbeam, vehData)
    local config, hasExactConfig = M.resolvePropConfig(jbeam, vehData)
    if not hasExactConfig then return nil end
    local match, matchCount = nil, 0
    for _, item in ipairs(session.poolPlan or {}) do
        if tonumber(item.ownerID) == ownerID and tonumber(item.networkVID) == vid
            and item.sessionId == session.id and tonumber(item.round) == tonumber(session.round)
            and tonumber(item.planEpoch) == tonumber(session.epoch)
            and tonumber(item.epoch) == tonumber(session.epoch)
            and item.model == jbeam and item.config == config
            and (item.status == "REGISTERING" or item.status == "REGISTERED" or item.status == "HELD") then
            match, matchCount = item, matchCount + 1
        end
    end
    return matchCount == 1 and match or nil
end

local function logNativeSpawnRejected(session, ownerID, vid, jbeam, vehData, group, currentCount)
    if type(LogInfo) ~= "function" then return end
    local fields = nativeSpawnDiagnosticFields(vehData)
    local signature = table.concat({ tostring(ownerID), tostring(vid), boundedDiagnosticValue(jbeam, 80),
        fields.jbm, fields.configName, fields.configurationName, fields.vcfModel, fields.vcfMainPartName,
        fields.vcfConfigName, fields.vcfConfigurationName, fields.partsRocks, fields.partsSteelCoilType, fields.partsCount,
        fields.vcfPartConfigFilename }, "\31")
    local state = session.nativeSpawnDiagnosticState
    if type(state) ~= "table" or state.round ~= session.round or state.epoch ~= session.epoch then
        state = { round = session.round, epoch = session.epoch, seen = {}, count = 0 }
        session.nativeSpawnDiagnosticState = state
    end
    if state.seen[signature] or state.count >= MAX_NATIVE_SPAWN_DIAGNOSTICS then return end
    state.seen[signature] = true
    state.count = state.count + 1
    local item = exactRejectedSpawnSlot(session, ownerID, vid, jbeam, vehData)
    local slot = item and tostring(item.index) or "unknown"
    local generation = item and tostring(item.generation) or "unknown"
    pcall(LogInfo, string.format(
        "Avalanche prop event=native_spawn session=%s round=%s epoch=%s owner=%s vid=%s slot=%s generation=%s " ..
            "jbm=%s configName=%s configurationName=%s vcfModel=%s vcfMainPartName=%s " ..
            "vcfConfigName=%s vcfConfigurationName=%s partsRocks=%s partsSteelCoilType=%s partsCount=%s vcfPartConfigFilename=%s " ..
            "vehicleCap=%s currentCount=%s effectiveMaxCars=%s " ..
            "outcome=group_or_native_registration_rejected",
        boundedDiagnosticValue(session.id, 80), tostring(session.round), tostring(session.epoch), tostring(ownerID),
        tostring(vid), slot, generation, fields.jbm, fields.configName, fields.configurationName,
        fields.vcfModel, fields.vcfMainPartName, fields.vcfConfigName, fields.vcfConfigurationName,
        fields.partsRocks, fields.partsSteelCoilType, fields.partsCount, fields.vcfPartConfigFilename,
        boundedDiagnosticValue(group and group.vehicleCap, 40), boundedDiagnosticValue(currentCount, 40),
        boundedDiagnosticValue(services_core.data and services_core.data.MaxCars, 40)))
end

local function vehicleID(v, key)
    return tonumber(v and v.vehicleID) or tonumber(key)
end

function M.captureBaseline(player)
    local vehicles = player and player.vehicles
    if type(vehicles) ~= "table" then return nil end
    local baseline = {}
    local function add(v, key)
        local id = vehicleID(v, key)
        if id and v and not v.isAi and isCatalogModel(v.jbeam) then baseline[id] = true end
    end
    if type(vehicles) == "table" and type(vehicles.forEach) == "function" then
        vehicles:forEach(add)
    elseif type(vehicles) == "table" then
        for key, v in pairs(vehicles) do add(v, key) end
    end
    return baseline
end

local function countNewPoolProps(player, baseline)
    local total = 0
    local function visit(v, key)
        local id = vehicleID(v, key)
        if id and not (baseline and baseline[id]) and v and not v.isAi and isCatalogModel(v.jbeam) then
            total = total + 1
        end
    end
    local vehicles = player and player.vehicles
    if type(vehicles) == "table" and type(vehicles.forEach) == "function" then
        vehicles:forEach(visit)
    elseif type(vehicles) == "table" then
        for key, v in pairs(vehicles) do visit(v, key) end
    end
    return total
end

local function bumpPoolGeneration(session)
    session.poolGeneration = (tonumber(session.poolGeneration) or 0) + 1
    return session.poolGeneration
end

-- ==== Lobby settings & pool configuration ====
-- ==== Prop catalog, capacity, plan building & native registration ====
local function nativeVehicleCount(player)
    local count = 0
    local function add(vehicle)
        if vehicle and not vehicle.isAi then count = count + 1 end
    end
    local vehicles = player and player.vehicles
    if type(vehicles) == "table" and type(vehicles.forEach) == "function" then
        vehicles:forEach(add)
    elseif type(vehicles) == "table" then
        for _, vehicle in pairs(vehicles) do add(vehicle) end
    end
    return count
end

local function participantFreeCapacities(participants)
    local maxCars = tonumber(services_core.data and services_core.data.MaxCars)
    if not maxCars or maxCars < 0 then return nil, nil, "native_capacity_unavailable" end
    local capacities, totalFree = {}, 0
    for _, participant in ipairs(participants) do
        local player = services_players.players:find(function(row)
            return tonumber(row.playerID) == tonumber(participant.playerID)
        end)
        local free = math.max(0, math.floor(maxCars - nativeVehicleCount(player)))
        capacities[participant.playerID] = free
        totalFree = totalFree + free
    end
    return capacities, totalFree
end

local function evaluatePoolAvailability(poolSize, allowed, catalogError, totalFree, capacityError, hasParticipants)
    if not allowed or not hasParticipants then
        return false, catalogError or "prop_catalog_unavailable"
    end
    if capacityError then return false, capacityError end
    local required = tonumber(poolSize)
    if not required or required < 1 then return false, "invalid_pool_settings" end
    if totalFree == nil or totalFree < required then return false, "native_vehicle_capacity" end
    return true, nil
end

function M.availability(session, rows)
    if not session or not propCatalog then return nil end
    local hasParticipants = #rows > 0
    local _, totalFree, capacityError
    if hasParticipants then
        _, totalFree, capacityError = participantFreeCapacities(rows)
    end
    local currentAllowed, currentCatalogError = propCatalog.getAllowedPropsForDifficulty(
        session.difficulty, session.trackId)
    local currentAvailable, currentReason = evaluatePoolAvailability(
        session.poolSize, currentAllowed, currentCatalogError, totalFree, capacityError, hasParticipants)
    local byDifficulty = {}
    for difficulty, preset in pairs(propCatalog.difficulties or {}) do
        local allowed, catalogError = propCatalog.getAllowedPropsForDifficulty(difficulty, session.trackId)
        local available, reason = evaluatePoolAvailability(
            preset.poolSize, allowed, catalogError, totalFree, capacityError, hasParticipants)
        byDifficulty[difficulty] = {
            available = available,
            reason = reason,
            poolSize = preset.poolSize,
            propCount = allowed and #allowed or 0,
        }
    end
    return {
        freeCapacity = totalFree,
        currentPoolAvailable = currentAvailable,
        currentPoolReason = currentReason,
        byDifficulty = byDifficulty,
    }
end

function M.createAvailability(playerID)
    local _, totalFree, capacityError = participantFreeCapacities({ { playerID = playerID } })
    return { freeCapacity = totalFree, reason = capacityError }
end

function M.buildPlan(session, participants)
    local enabled, catalogError = propCatalog.getAllowedPropsForDifficulty(session.difficulty, session.trackId)
    if not enabled or #participants == 0 then return nil, nil, catalogError or "prop_catalog_unavailable" end
    local capacities, _, capacityError = participantFreeCapacities(participants)
    if not capacities then return nil, nil, capacityError end
    local assigned = {}
    for _, participant in ipairs(participants) do
        assigned[participant.playerID] = 0
    end
    local plan, owners = {}, {}
    for i = 1, session.poolSize do
        local participant, bestCount
        for _, candidate in ipairs(participants) do
            local available = capacities[candidate.playerID] or 0
            local current = assigned[candidate.playerID] or 0
            if available > 0 and (bestCount == nil or current < bestCount) then
                participant, bestCount = candidate, current
            end
        end
        if not participant then return nil, nil, "native_vehicle_capacity" end
        local entry = enabled[((i - 1) % #enabled) + 1]
        plan[i] = { index = i, ownerID = participant.playerID, model = entry.model,
            config = entry.config, profileId = entry.category, status = "PLANNED", generation = 1,
            sessionId = session.id, round = session.round, planEpoch = session.epoch }
        owners[participant.playerID] = true
        assigned[participant.playerID] = assigned[participant.playerID] + 1
        capacities[participant.playerID] = capacities[participant.playerID] - 1
    end
    local ownerList = {}
    for id in pairs(owners) do ownerList[#ownerList + 1] = id end
    table.sort(ownerList)
    return plan, ownerList
end

--- Native services_vehicles mode-owned cap exception. BeamMP still enforces its global MaxCars;
--- this excludes only the number of props assigned to an owner from BeamJoy's per-player cap.
--- Ordinary rocks already registered at round start are baselined and never consume pool slots.
--- The native callback has no reliable source marker, so the exception is restricted to an
--- assigned owner, preparation phase, exact allowlisted model/config, and free planned slots.
function M.reserveNativeSpawn(session, player, jbeam, vehData, vehID)
    if not player or not session then return false end
    local baseline = session.propBaselines and session.propBaselines[player.playerID]
    if (session.phase ~= "PREPARING" and session.phase ~= "COUNTDOWN")
        or session.propsReady == true or session.propBaselineReady ~= true
        or type(baseline) ~= "table" then return false end
    local config, hasExactConfig = M.resolvePropConfig(jbeam, vehData)
    if not hasExactConfig or not propCatalog or not propCatalog.isAllowed(jbeam, config) then return false end
    local id = tonumber(vehID)
    if not id then return false end
    local assigned, totalAssigned = 0, 0
    local matchingVIDSlot, matchingVIDCount = nil, 0
    for _, item in ipairs(session.poolPlan or {}) do
        if tonumber(item.ownerID) == tonumber(player.playerID) then totalAssigned = totalAssigned + 1 end
        if tonumber(item.ownerID) == tonumber(player.playerID) and item.model == jbeam and item.config == config then
            assigned = assigned + 1
            if item.sessionId ~= session.id or tonumber(item.round) ~= tonumber(session.round)
                or tonumber(item.planEpoch) ~= tonumber(session.epoch)
                or not tonumber(item.generation) or tonumber(item.generation) < 1
                or tonumber(item.generation) % 1 ~= 0 then return false end
        end
        if tonumber(item.ownerID) == tonumber(player.playerID) and tonumber(item.networkVID) == id then
            matchingVIDCount = matchingVIDCount + 1
            matchingVIDSlot = item
        end
    end
    if assigned == 0 then return false end
    if baseline[id] then return false end
    if matchingVIDCount > 1 then return false end
    if matchingVIDCount == 1 then
        local current = player.vehicles and player.vehicles[id]
        return tonumber(matchingVIDSlot.ownerID) == tonumber(player.playerID)
            and matchingVIDSlot.model == jbeam and matchingVIDSlot.config == config
            and tonumber(matchingVIDSlot.epoch) == tonumber(session.epoch)
            and (matchingVIDSlot.status == "REGISTERING" or matchingVIDSlot.status == "REGISTERED"
                or matchingVIDSlot.status == "HELD")
            and (not current or (not current.isAi and current.jbeam == jbeam))
    end
    local reserved
    local reservedCount = 0
    for _, item in ipairs(session.poolPlan or {}) do
        if tonumber(item.ownerID) == tonumber(player.playerID) and item.model == jbeam and item.config == config then
        if item.networkVID == nil and item.status == "PLANNED"
            and tonumber(item.epoch) == nil then
                reserved = reserved or item
            else
                reservedCount = reservedCount + 1
            end
        end
    end
    if not reserved or reservedCount >= assigned then return false end
    local current = player.vehicles and player.vehicles[id]
    if current then return false end
    local count = countNewPoolProps(player, baseline)
    if count >= totalAssigned then return false end
    reserved.networkVID, reserved.epoch, reserved.status = id, session.epoch, "REGISTERING"
    reserved.ownerID = tonumber(player.playerID)
    bumpPoolGeneration(session)
    session.propReadyOwners[player.playerID] = false
    session.propsReady = false
    return true
end

function M.hasDuplicateVID(session, player, vehID)
    local id = tonumber(vehID)
    if not session or not id or type(session.poolPlan) ~= "table" then return false end
    local matches = 0
    for _, item in ipairs(session.poolPlan) do
        if tonumber(item.ownerID) == tonumber(player.playerID) and tonumber(item.networkVID) == id then
            matches = matches + 1
            if matches > 1 then return true end
        end
    end
    return false
end

function M.isNativeReady(session, ownerID)
    local owner = services_players.players:find(function(player)
        return tonumber(player.playerID) == tonumber(ownerID)
    end)
    if not owner then return false end
    local seenVIDs = {}
    for _, item in ipairs(session.poolPlan or {}) do
        if tonumber(item.ownerID) == tonumber(ownerID) then
            local id = tonumber(item.networkVID)
            if id and seenVIDs[id] then return false end
            if id then seenVIDs[id] = true end
            local native = id and owner.vehicles and owner.vehicles[id]
            if not id or not native or native.isAi or native.jbeam ~= item.model
                or tonumber(item.epoch) ~= tonumber(session.epoch)
                or item.sessionId ~= session.id or tonumber(item.round) ~= tonumber(session.round)
                or tonumber(item.planEpoch) ~= tonumber(session.epoch)
                or (item.status ~= "REGISTERED" and item.status ~= "HELD")
                or not propCatalog.isAllowed(item.model, item.config) then return false end
        end
    end
    return true
end

--- A real BeamMP deletion callback retires a baseline VID only when the current owner and the
--- registered entry still match. This is necessary because BeamMP may reuse local vehicle IDs.
---@param session table?
---@param playerID integer
---@param vehID integer
---@param registered table? current BeamJoy registry entry captured before vehicles.lua removes it
function M.deleted(session, playerID, vehID, registered)
    local id = tonumber(vehID)
    local ownerID = tonumber(playerID)
    local owner = services_players.players:find(function(player)
        return tonumber(player.playerID) == ownerID
    end)
    if not id or not session or session.poolAssignments and not session.poolAssignments[ownerID]
        or type(registered) ~= "table" or not isCatalogModel(registered.jbeam)
        or tonumber(registered.vehicleID) ~= id or tonumber(registered.pid) ~= ownerID
        or registered.serverVehicleID ~= (tostring(ownerID) .. "-" .. tostring(id))
        or not owner or type(owner.vehicles) ~= "table" or owner.vehicles[id] ~= nil then return end
    local baseline = session.propBaselines and session.propBaselines[ownerID]
    if type(baseline) == "table" then baseline[id] = nil end
    for _, item in ipairs(session.poolPlan or {}) do
        if tonumber(item.ownerID) == ownerID and tonumber(item.networkVID) == id
            and tonumber(item.epoch) == tonumber(session.epoch)
            and item.sessionId == session.id and tonumber(item.round) == tonumber(session.round)
            and tonumber(item.planEpoch) == tonumber(session.epoch) then
            if session.phase == "ACTIVE" then
                logPropSlotEvent("native_delete", session, ownerID, item, id, "outcome=deleted_active_reset")
                return item, true
            end
            if session.phase ~= "PREPARING" and session.phase ~= "COUNTDOWN" then return end
            logPropSlotEvent("native_delete", session, ownerID, item, id, "outcome=deleted")
            item.networkVID, item.epoch, item.status = nil, nil, "PLANNED"
            item.generation = (tonumber(item.generation) or 0) + 1
            item.diagnosticGeneration, item.diagnosticEvents = nil, nil
            bumpPoolGeneration(session)
            session.propReadyOwners[ownerID] = false
            session.poolReleaseOwners[ownerID] = nil
            session.propsReady = false
            session.propPendingDiagnostic = { code = "network_registration_pending",
                context = { reason = "replacement_slot_pending", ownerID = ownerID, index = item.index } }
            return item
        end
    end
end

function M.registered(session, playerID, vehID, registered, config)
    local id, ownerID = tonumber(vehID), tonumber(playerID)
    if not id or not session or not isPoolPreparationPhase(session)
        or not registered or tonumber(registered.vehicleID) ~= id
        or tonumber(registered.pid) ~= ownerID or not isCatalogModel(registered.jbeam)
        or type(config) ~= "string" then return false end
    for _, item in ipairs(session.poolPlan or {}) do
        if tonumber(item.ownerID) == ownerID and tonumber(item.networkVID) == id
            and tonumber(item.epoch) == tonumber(session.epoch) and item.status == "REGISTERING"
            and item.sessionId == session.id and tonumber(item.round) == tonumber(session.round)
            and tonumber(item.planEpoch) == tonumber(session.epoch)
            and item.model == registered.jbeam and item.config == config
            and propCatalog.isAllowed(item.model, item.config) then
            item.status = "REGISTERED"
            logPropSlotEvent("native_register", session, ownerID, item, id, "outcome=accepted config=" .. config)
            return true
        end
    end
    return false
end

function M.registrationFailed(session, playerID, vehID)
    local id, ownerID = tonumber(vehID), tonumber(playerID)
    if not id or not session or not isPoolPreparationPhase(session) then return end
    for _, item in ipairs(session.poolPlan or {}) do
        if tonumber(item.ownerID) == ownerID and tonumber(item.networkVID) == id
            and tonumber(item.epoch) == tonumber(session.epoch) and item.status == "REGISTERING"
            and item.sessionId == session.id and tonumber(item.round) == tonumber(session.round)
            and tonumber(item.planEpoch) == tonumber(session.epoch) then
            logPropSlotEvent("native_register", session, ownerID, item, id, "outcome=rejected")
            item.networkVID, item.epoch, item.status = nil, nil, "PLANNED"
            item.generation = (tonumber(item.generation) or 0) + 1
            item.diagnosticGeneration, item.diagnosticEvents = nil, nil
            bumpPoolGeneration(session)
            return item
        end
    end
end

function M.spawnRejected(session, playerID, vehID, jbeam, vehData, group, currentCount)
    local ownerID, id = tonumber(playerID), tonumber(vehID)
    local isPoolOwner = session and ((session.poolAssignments and session.poolAssignments[ownerID])
        or tonumber(session.propOwnerID) == ownerID)
    if not id or not session or not isPoolPreparationPhase(session)
        or not isPoolOwner or not isCatalogModel(jbeam) then return end
    logNativeSpawnRejected(session, ownerID, id, jbeam, vehData, group, currentCount)
end

return M
