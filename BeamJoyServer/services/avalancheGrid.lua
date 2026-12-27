local M = { dependencies = { "services_avalancheCrew", "services_vehicles", "utils_activityBounds", "services_avalancheCatalog",
    "services_avalanchePropPool" } }

local propPool = require("services/avalanchePropPool")

-- === Constants, state & phase helpers ===
local resetWhitelist = { "rocks", "Puck", "steel_coil", "tirestacks", "ball", "blockwall", "engine_props" }
local propCatalog = services_avalancheCatalog
-- Plans use enabled catalog entries and are bounded and preflighted against
-- BeamMP MaxCars; the existing narrow activity vehicleCap exception remains unchanged.
local MAX_PROP_POOL_SIZE = propCatalog.poolSizeMax
local settings, availableTracks, enabledTracks
local sessions, playerSessions = {}, {}

function M.hasSessions()
    return next(sessions) ~= nil
end
-- A slot outlives its lobby while a connected client still owns its geometry.
local slotCleanup, playerCleanup, cleanupReceipts = {}, {}, {}
local cleanupSequence = 0
local membershipSequence = 0
local snapshotSequence = 0
local slotOffsets = { 0, 2600 }
-- Match the Runner's bounded wait for BeamMP's spawn echo before deleting props.
local PROP_DRAIN_SECONDS = 5
local PROP_PREPARATION_TIMEOUT_SECONDS = 60
local RESULTS_DISPLAY_SECONDS = 5
local RESULTS_RETURN_TIMEOUT_SECONDS = 20
local PROGRESS_RATE_LIMIT_MS = 220
local PROGRESS_MAX_PER_SECOND = 4
local PROGRESS_MAX_DISTANCE = 100000
local drainingSlots = {}
local resetRound
local finishTimedOutRound
local allPoolOwnersReady

-- === Normalization, validation & diagnostics ===
local function boundedDiagnosticValue(value, limit)
    local rendered = tostring(value):gsub("[%c]", " ")
    return rendered:sub(1, limit or 160)
end

-- All phase timestamps come from the same server clock as snapshot.serverTime.
local function setPhase(session, phase, reason)
    if session.phase ~= phase or session.phaseStartedAt == nil then
        session.phaseStartedAt = os.time()
    end
    session.phase = phase
    if phase ~= "COUNTDOWN" then session.countdownEndsAt = nil end
    if phase ~= "ACTIVE" then session.roundEndsAt = nil end
    session.statusReason = reason and boundedDiagnosticValue(reason, 160) or nil
end

local function isPoolPreparationPhase(session)
    return session.phase == "PREPARING" or session.phase == "COUNTDOWN"
end

local function propDiagnosticText(diagnostic)
    if type(diagnostic) ~= "table" then return "legacy_unspecified" end
    local code = type(diagnostic.code) == "string" and diagnostic.code:match("^[%w_%-]+$")
        and diagnostic.code:sub(1, 64) or "invalid_diagnostic"
    local context = type(diagnostic.context) == "table" and diagnostic.context or {}
    local fields = {}
    local count = 0
    local pos = context.pos
    if type(pos) == "table" then
        local function finite(value)
            return type(value) == "number" and value == value
                and value ~= math.huge and value ~= -math.huge
        end
        if finite(pos.x) and finite(pos.y) and finite(pos.z) then
            fields[#fields + 1] = string.format("pos=%.3f,%.3f,%.3f", pos.x, pos.y, pos.z)
            count = count + 1
        end
    end
    for _, key in ipairs({ "stage", "cycle", "vid", "resetAck", "surfaceZ", "z", "speed", "delta" }) do
        local value = context[key]
        if type(value) == "string" or type(value) == "boolean"
            or type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge then
            fields[#fields + 1] = key .. "=" .. boundedDiagnosticValue(value)
            count = count + 1
        end
    end
    for key, value in pairs(context) do
        if count < 12 and type(key) == "string" and key:match("^[%w_]+$")
            and key ~= "stage" and key ~= "cycle" and key ~= "vid" and key ~= "resetAck"
            and key ~= "surfaceZ" and key ~= "z" and key ~= "speed" and key ~= "delta"
            and (type(value) == "string" or type(value) == "boolean" or type(value) == "number"
                and value == value and value ~= math.huge and value ~= -math.huge) then
            fields[#fields + 1] = key .. "=" .. boundedDiagnosticValue(value,
                key == "poolPlanSummary" and 2400 or 160)
            count = count + 1
        end
    end
    table.sort(fields)
    return code .. (#fields > 0 and (" " .. table.concat(fields, " ")) or "")
end

local function logPropFailure(code, session, playerID, detail)
    if type(LogError) ~= "function" then return end
    pcall(LogError, string.format(
        "Avalanche prop preparation failed code=%s session=%s round=%s track=%s owner=%s%s",
        tostring(code), tostring(session and session.id), tostring(session and session.round),
        tostring(session and session.trackId), tostring(playerID), detail and (" " .. detail) or ""))
end

local function poolPlanSummary(plan)
    local entries = {}
    for index, item in ipairs(type(plan) == "table" and plan or {}) do
        if type(item) == "table" then
            entries[#entries + 1] = table.concat({ tostring(index), "idx=" .. tostring(item.index),
                "owner=" .. tostring(item.ownerID), "model=" .. tostring(item.model),
                "config=" .. tostring(item.config), "profile=" .. tostring(item.profileId),
                "vid=" .. tostring(item.networkVID), "epoch=" .. tostring(item.epoch) }, ",")
        else
            entries[#entries + 1] = tostring(index) .. "=<" .. type(item) .. ">"
        end
    end
    return table.concat(entries, ";"):gsub("[%c]", " "):sub(1, 2400)
end

-- === Arena reservation and drain ===
local function pruneDrainingSlots(now)
    local current = now or os.time()
    local changed = false
    for slot, releaseAt in pairs(drainingSlots) do
        if releaseAt ~= nil and current >= releaseAt then
            drainingSlots[slot] = nil
            changed = true
        end
    end
    return changed
end

local function isSlotDraining(slot)
    local releaseAt = drainingSlots[slot]
    return slotCleanup[slot] ~= nil or (releaseAt ~= nil and os.time() < releaseAt)
end

local function notifyFootballAvailability()
    if services_footballGrid and type(services_footballGrid.pushSessionsList) == "function" then
        services_footballGrid.pushSessionsList()
    end
end

local function beginPropDrain(session)
    if session.round and session.drainingRound ~= session.round then
        session.drainingRound = session.round
        drainingSlots[session.slot] = os.time() + PROP_DRAIN_SECONDS
    end
end

local function slotBounds(slot)
    local x = slotOffsets[slot]
    -- Cover both bundled splines and reset volumes, including the wide lower triggers.
    return { minX = x - 1000, maxX = x + 1400, minY = -1300, maxY = 1400, minZ = 200, maxZ = 900 }
end

local function computeSlotAvailability()
    local occupiedBySession = {}
    for _, session in pairs(sessions) do
        if session.slot ~= nil then occupiedBySession[session.slot] = true end
    end
    local occupiedSlots = 0
    local drainingCount = 0
    local hasFreeSlot = false
    for slot in ipairs(slotOffsets) do
        local hasSession = occupiedBySession[slot] == true
        local draining = isSlotDraining(slot)
        if draining then drainingCount = drainingCount + 1 end
        if hasSession or draining then
            occupiedSlots = occupiedSlots + 1
        else
            local bounds = slotBounds(slot)
            local blockedByFootball = services_footballGrid
                and type(services_footballGrid.conflictsWithArenaBounds) == "function"
                and services_footballGrid.conflictsWithArenaBounds(bounds)
            if not blockedByFootball then hasFreeSlot = true end
        end
    end
    local maxSlots = #slotOffsets
    return {
        occupiedSlots = occupiedSlots,
        maxSlots = maxSlots,
        drainingSlots = drainingCount,
        canCreate = hasFreeSlot and occupiedSlots < maxSlots,
    }
end

local function reserveSlot()
    for slot in ipairs(slotOffsets) do
        local occupied = false
        for _, session in pairs(sessions) do
            if session.slot == slot then occupied = true; break end
        end
        local bounds = slotBounds(slot)
        if not occupied and not isSlotDraining(slot) and (not services_footballGrid or not services_footballGrid.conflictsWithArenaBounds
            or not services_footballGrid.conflictsWithArenaBounds(bounds)) then return slot end
    end
end

function M.conflictsWithArenaBounds(bounds)
    for _, session in pairs(sessions) do
        if utils_activityBounds.overlaps(bounds, slotBounds(session.slot)) then return true end
    end
    for slot in ipairs(slotOffsets) do
        if isSlotDraining(slot) and utils_activityBounds.overlaps(bounds, slotBounds(slot)) then return true end
    end
    return false
end

local function trackCapacity(trackId)
    for _, track in ipairs(availableTracks) do
        if track.id == trackId then return track.maxParticipants end
    end
end

local function validTrackId(id)
    if type(id) ~= "string" or #id < 1 or #id > 64 or id:find("..", 1, true)
        or id:find("/", 1, true) or id:find("\\", 1, true) or not id:match("^[A-Za-z0-9 _%-]+$") then
        return false
    end
    for _, track in ipairs(enabledTracks) do
        if track.id == id then return true end
    end
    return false
end

-- === Participant progress and ranking ===
local function isFiniteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function clearParticipantProgress(participant)
    participant.progress = nil
    participant.distanceToFinish = nil
    participant.rank = nil
    participant.tied = nil
    participant.lastProgressAtMs = nil
    participant.progressWindowSec = nil
    participant.progressWindowCount = nil
end

local function clearRoundProgress(session)
    if not session then return end
    session.lastProgressBroadcastSec = nil
    for _, participant in pairs(session.participants or {}) do
        clearParticipantProgress(participant)
    end
end

local function progressBucket(progress)
    return math.floor(progress * 1000 + 0.5)
end

local function computeRanks(session)
    local previous = {}
    local ranked = {}
    for id, participant in pairs(session and session.participants or {}) do
        previous[id] = { rank = participant.rank, tied = participant.tied }
        participant.rank = nil
        participant.tied = nil
        if isFiniteNumber(participant.progress) and participant.progress >= 0 and participant.progress <= 1
            and isFiniteNumber(participant.distanceToFinish) and participant.distanceToFinish >= 0 then
            ranked[#ranked + 1] = participant
        end
    end
    table.sort(ranked, function(a, b)
        local bucketA, bucketB = progressBucket(a.progress), progressBucket(b.progress)
        if bucketA ~= bucketB then return bucketA > bucketB end
        return a.playerID < b.playerID
    end)
    local index = 1
    while index <= #ranked do
        local bucket = progressBucket(ranked[index].progress)
        local groupEnd = index
        while groupEnd + 1 <= #ranked and progressBucket(ranked[groupEnd + 1].progress) == bucket do
            groupEnd = groupEnd + 1
        end
        local isTie = groupEnd > index
        for pos = index, groupEnd do
            ranked[pos].rank = index
            ranked[pos].tied = isTie
        end
        index = groupEnd + 1
    end
    local changed = false
    for id, participant in pairs(session and session.participants or {}) do
        local prev = previous[id]
        if prev.rank ~= participant.rank or prev.tied ~= participant.tied then
            changed = true
        end
    end
    return #ranked, changed
end

-- === Network snapshots and lobby list ===
local function participantRows(session)
    local rows = {}
    if not session then return rows end
    for _, participant in pairs(session.participants) do
        local row = {
            playerID = participant.playerID,
            playerName = participant.playerName,
            status = participant.status,
            startSlot = participant.startSlot,
            membershipGeneration = participant.membershipGeneration,
        }
        if isFiniteNumber(participant.progress) then row.progress = participant.progress end
        if isFiniteNumber(participant.distanceToFinish) then row.distanceToFinish = participant.distanceToFinish end
        if type(participant.rank) == "number" then
            row.rank = participant.rank
            row.tied = participant.tied == true
        end
        rows[#rows + 1] = row
    end
    table.sort(rows, function(a, b) return a.playerID < b.playerID end)
    return rows
end

local function buildSessionSnapshot(session, errorCode, playerID)
    local currentMap = tostring(services_core.getCurrentMap() or "")
    snapshotSequence = snapshotSequence + 1
    local cleanup = playerCleanup[playerID]
    local cleanupPending = session and session.phase == "LOBBY" and next(session.cleanupPending) ~= nil or false
    local participants = participantRows(session)
    local readyCount = 0
    local rankedCount = 0
    local returnReadyCount = 0
    for _, participant in ipairs(participants) do
        local entry = session.participants[participant.playerID]
        if entry.startReady == true then readyCount = readyCount + 1 end
        if type(entry.rank) == "number" then rankedCount = rankedCount + 1 end
        if session.returnReady and session.returnReady[participant.playerID] == true then
            returnReadyCount = returnReadyCount + 1
        end
    end
    local pending = session and session.propPendingDiagnostic
    local pendingReason = type(pending) == "table" and type(pending.context) == "table"
        and pending.context.reason or nil
    if not cleanup and cleanupPending then
        local receipt = cleanupReceipts[playerID]
        if receipt and receipt.session == session and receipt.round == (session.round or 0) then cleanup = receipt end
    end
    local out = {
        sequence = snapshotSequence,
        snapshotVersion = 1,
        phaseStartedAt = session and session.phaseStartedAt or nil,
        propCounts = propPool.counts(session),
        participantReadyCount = readyCount,
        participantTotalCount = #participants,
        rankedCount = rankedCount,
        returnReadyCount = returnReadyCount,
        returnTotalCount = session and session.phase == "RESULTS" and #participants or 0,
        statusReason = session and (session.statusReason
            or pendingReason and boundedDiagnosticValue(pendingReason, 160)) or nil,
        active = session ~= nil,
        sessionId = session and session.id or nil,
        phase = session and session.phase or "INACTIVE",
        trackId = session and session.trackId or nil,
        map = session and session.map or nil,
        hostID = session and session.hostID or nil,
        propOwnerID = session and (session.propOwnerID or false) or false,
        propOwners = session and session.propOwners or {},
        poolPlan = session and session.poolPlan or {},
        poolGeneration = session and session.poolGeneration or nil,
        propPoolSize = session and session.poolSize or nil,
        poolSize = session and session.poolSize or nil,
        difficulty = session and session.difficulty or nil,
        releaseInterval = session and session.releaseInterval or nil,
        roundDurationSec = session and session.roundDurationSec or propCatalog.roundDurationDefault,
        propGhostSec = session and session.propGhostSec or propCatalog.propGhostDefault,
        roundDurationMin = propCatalog.roundDurationMin,
        roundDurationMax = propCatalog.roundDurationMax,
        propGhostMin = propCatalog.propGhostMin,
        propGhostMax = propCatalog.propGhostMax,
        roundEndsAt = session and session.roundEndsAt or nil,
        poolAvailability = session and propPool.availability(session, participants) or nil,
        -- Idle viewers only: native vehicle slots the future host would have for the pool.
        createAvailability = not session and playerID and propPool.createAvailability(playerID) or nil,
        propReadyOwners = session and session.propReadyOwners or {},
        poolReleaseOwners = session and session.poolReleaseOwners or {},
        startBarrier = session and session.startBarrier or nil,
        preparationEndsAt = session and session.preparationEndsAt or nil,
        propCatalog = propCatalog and propCatalog.entries or {},
        propProfiles = propCatalog and propCatalog.profiles or {},
        difficulties = propCatalog and propCatalog.difficulties or {},
        poolSizeMin = propCatalog and propCatalog.poolSizeMin,
        poolSizeMax = propCatalog and propCatalog.poolSizeMax,
        intervalMin = propCatalog and propCatalog.intervalMin,
        intervalMax = propCatalog and propCatalog.intervalMax,
        propsReady = session and session.propsReady == true or false,
        cleanupPending = cleanupPending,
        awaitingCleanup = playerCleanup[playerID] ~= nil,
        cleanupSessionId = cleanup and cleanup.session.id or nil,
        cleanupRound = cleanup and cleanup.round or nil,
        cleanupTicket = cleanup and cleanup.ticket or nil,
        participants = participants,
        offsetX = session and slotOffsets[session.slot] or nil,
        startCount = session and session.startCount or nil,
        maxParticipants = session and trackCapacity(session.trackId) or nil,
        availableTracks = enabledTracks,
        resetWhitelist = resetWhitelist,
        settings = settings,
        countdownEndsAt = session and session.phase == "COUNTDOWN" and session.countdownEndsAt or nil,
        startedAt = session and session.startedAt or nil,
        round = session and session.round or 0,
        epoch = session and session.epoch or 0,
        winner = session and session.winner or nil,
        winnerTimeMs = session and session.winnerTimeMs or nil,
        serverTime = os.time(),
        currentMap = currentMap,
    }
    if errorCode then out.errorCode = errorCode end
    return out
end
local function sendTo(id, errorCode)
    communications_tx.sendToPlayer(id, "avalancheState", buildSessionSnapshot(playerSessions[id], errorCode, id))
end

local function publishLobbies(target)
    local lobbies = {}
    for _, session in pairs(sessions) do
        if session.phase == "LOBBY" then
            local participants = participantRows(session)
            lobbies[#lobbies + 1] = {
                sessionId = session.id, trackId = session.trackId, map = session.map,
                hostName = session.participants[session.hostID].playerName,
                count = #participants, capacity = trackCapacity(session.trackId),
                difficulty = session.difficulty, poolSize = session.poolSize,
                releaseInterval = session.releaseInterval,
                roundDurationSec = session.roundDurationSec, propGhostSec = session.propGhostSec,
            }
        end
    end
    table.sort(lobbies, function(a, b) return a.sessionId < b.sessionId end)
    local slotInfo = computeSlotAvailability()
    communications_tx.sendToPlayer(target or communications_tx.ALL_PLAYERS, "avalancheLobbies", {
        lobbies = lobbies,
        availableTracks = enabledTracks,
        settings = settings,
        occupiedSlots = slotInfo.occupiedSlots,
        maxSlots = slotInfo.maxSlots,
        drainingSlots = slotInfo.drainingSlots,
        canCreate = slotInfo.canCreate,
    })
end

function M.refreshLobbies()
    publishLobbies()
end

local function broadcast(session, errorCode)
    for id in pairs(session.participants) do sendTo(id, errorCode) end
    publishLobbies()
end

-- === Cleanup tickets and receipts ===
local function requireCleanup(session, playerID)
    if session.cleanupPending[playerID] then return end
    cleanupSequence = cleanupSequence + 1
    local cleanup = { session = session, round = session.round or 0, ticket = cleanupSequence }
    session.cleanupPending[playerID] = cleanup
    playerCleanup[playerID] = cleanup
    slotCleanup[session.slot] = session
end

local function releaseCleanup(playerID, cleanup)
    local session = cleanup.session
    playerCleanup[playerID], session.cleanupPending[playerID] = nil, nil
    if not next(session.cleanupPending) then slotCleanup[session.slot] = nil end
end

local function matchesCleanup(cleanup, sessionId, round)
    return cleanup and cleanup.session.id == sessionId and cleanup.round == round
end

local function participantCount(session)
    local count = 0
    for _ in pairs(session.participants) do count = count + 1 end
    return count
end

function M.findSessionByParticipant(playerID)
    return playerSessions[playerID] or playerSessions[tonumber(playerID)]
end

local function addParticipant(session, ctxt)
    membershipSequence = membershipSequence + 1
    playerSessions[ctxt.senderID] = session
    if session.round then requireCleanup(session, ctxt.senderID) end
    session.participants[ctxt.senderID] = {
        playerID = ctxt.senderID,
        playerName = tostring(ctxt.sender.playerName or ("Player " .. tostring(ctxt.senderID))),
        status = "WAITING",
        membershipGeneration = membershipSequence,
    }
end

function M.avalancheStateRequest(ctxt)
    if ctxt and ctxt.senderID then
        sendTo(ctxt.senderID)
        publishLobbies(ctxt.senderID)
    end
end

local function lobbyHostSession(ctxt, sessionId)
    local session = playerSessions[ctxt.senderID]
    if session and session.id == sessionId and session.hostID == ctxt.senderID
        and session.phase == "LOBBY" then return session end
end

function M.avalancheSetTrack(ctxt, sessionId, trackId)
    if not ctxt or not ctxt.sender then return end
    local session = lobbyHostSession(ctxt, sessionId)
    if not session or not validTrackId(trackId) then return end
    local capacity = trackCapacity(trackId)
    if capacity and participantCount(session) > capacity then return sendTo(ctxt.senderID, "lobby_full") end
    session.trackId = trackId
    broadcast(session)
end

function M.avalancheSetPool(ctxt, sessionId, options)
    if not ctxt or not ctxt.sender or type(options) ~= "table" then return end
    local session = lobbyHostSession(ctxt, sessionId)
    if not session then return end
    local difficulty = type(options.difficulty) == "string" and options.difficulty or ""
    local preset = propCatalog and propCatalog.difficulties[difficulty]
    if options.difficulty ~= nil and (difficulty == "" or not preset) then
        return sendTo(ctxt.senderID, "invalid_pool_settings")
    end
    local size = propCatalog and propCatalog.clampPoolSize(options.poolSize)
    local interval = propCatalog and propCatalog.clampInterval(options.releaseInterval)
    local duration = session.roundDurationSec
    local ghost = session.propGhostSec
    if options.roundDurationSec ~= nil then duration = propCatalog.clampRoundDuration(options.roundDurationSec) end
    if options.propGhostSec ~= nil then ghost = propCatalog.clampPropGhost(options.propGhostSec) end
    if options.poolSize ~= nil and not size or options.releaseInterval ~= nil and not interval then
        return sendTo(ctxt.senderID, "invalid_pool_settings")
    end
    if preset then
        size = size or preset.poolSize
        interval = interval or preset.intervalSeconds
        if interval < preset.intervalMin or interval > preset.intervalMax then
            return sendTo(ctxt.senderID, "invalid_pool_settings")
        end
    end
    if not size or not interval or not duration or ghost == nil then
        return sendTo(ctxt.senderID, "invalid_pool_settings") end
    if preset then session.difficulty = difficulty end
    session.poolSize, session.releaseInterval = size, interval
    session.roundDurationSec, session.propGhostSec = duration, ghost
    broadcast(session)
end

-- === Native vehicle entry points ===
M.resolvePropConfig = propPool.resolvePropConfig

function M.onNativeVehicleDeleted(playerID, vehID, registered)
    local session = M.findSessionByParticipant(playerID)
    local item, active = propPool.deleted(session, playerID, vehID, registered)
    if not item then return end
    local ownerID, id = tonumber(playerID), tonumber(vehID)
    if active then
        resetRound(session, "active_pool_prop_deleted", { ownerID = ownerID, vid = id })
        broadcast(session, "props_not_ready")
        return
    end
    if session.phase == "COUNTDOWN" then
        session.countdownEndsAt = nil
        session.countdownGeneration = (session.countdownGeneration or 0) + 1
        session.replacementGeneration = (session.replacementGeneration or 0) + 1
        local replacementGeneration = session.replacementGeneration
        local sessionId, round, epoch = session.id, session.round, session.epoch
        session.replacementDeadlineAt = os.time() + PROP_PREPARATION_TIMEOUT_SECONDS
        utils_async.delayTask(function()
            if sessions[sessionId] ~= session or session.round ~= round or session.epoch ~= epoch
                or session.phase ~= "COUNTDOWN"
                or session.replacementGeneration ~= replacementGeneration
                or allPoolOwnersReady(session) then return end
            logPropFailure("replacement_registration_timeout", session, ownerID,
                "slot=" .. tostring(item.index) .. " generation=" .. tostring(item.generation))
            resetRound(session, "replacement_registration_timeout",
                { ownerID = ownerID, index = item.index })
            broadcast(session, "props_not_ready")
        end, PROP_PREPARATION_TIMEOUT_SECONDS,
            "avalanche-replacement-" .. sessionId .. "-" .. round .. "-" .. replacementGeneration)
    end
    broadcast(session)
end

function M.onNativeVehicleRegistered(playerID, vehID, registered, config)
    local session = M.findSessionByParticipant(tonumber(playerID))
    if not propPool.registered(session, playerID, vehID, registered, config) then return false end
    broadcast(session)
    return true
end

function M.onNativeVehicleRegistrationFailed(playerID, vehID)
    local ownerID = tonumber(playerID)
    local session = M.findSessionByParticipant(ownerID)
    local item = propPool.registrationFailed(session, playerID, vehID)
    if not item then return end
    resetRound(session, "replacement_registration_failed", { ownerID = ownerID, index = item.index })
    broadcast(session, "props_not_ready")
end

function M.onNativeVehicleSpawnRejected(playerID, vehID, jbeam, vehData, group, currentCount)
    local session = M.findSessionByParticipant(tonumber(playerID))
    propPool.spawnRejected(session, playerID, vehID, jbeam, vehData, group, currentCount)
end

-- === Public handlers & service API ===
function M.canApplyTracks(candidate, fallback)
    local capacity = trackCapacity(fallback)
    for _, session in pairs(sessions) do
        if session.phase == "LOBBY" and not candidate[session.trackId]
            and capacity and participantCount(session) > capacity then return false end
    end
    return true
end

function M.configure(newSettings, catalog, tracks, publish)
    settings, availableTracks, enabledTracks = newSettings, catalog, tracks
    if not publish then return end
    for _, session in pairs(sessions) do
        if session.phase == "LOBBY" and not validTrackId(session.trackId) then
            session.trackId = settings.tracks[1]
        end
        for id in pairs(session.participants) do sendTo(id) end
    end
    publishLobbies()
end

-- Optional host-chosen pool settings for the new lobby. Returns nil + error code when invalid;
-- nothing is clamped or shrunk silently. A nil `opts` keeps the legacy defaults.
local function validateCreateOptions(ctxt, trackId, opts)
    if opts == nil then return {} end
    if type(opts) ~= "table" or not propCatalog then return nil, "invalid_pool_settings" end
    local difficulty = opts.difficulty == nil and "medium" or opts.difficulty
    local preset = type(difficulty) == "string" and propCatalog.difficulties[difficulty] or nil
    if not preset then return nil, "invalid_pool_settings" end
    local size, interval = preset.poolSize, preset.intervalSeconds
    if opts.poolSize ~= nil then size = propCatalog.clampPoolSize(opts.poolSize) end
    if opts.releaseInterval ~= nil then interval = propCatalog.clampInterval(opts.releaseInterval) end
    local duration = propCatalog.roundDurationDefault
    local ghost = propCatalog.propGhostDefault
    if opts.roundDurationSec ~= nil then duration = propCatalog.clampRoundDuration(opts.roundDurationSec) end
    if opts.propGhostSec ~= nil then ghost = propCatalog.clampPropGhost(opts.propGhostSec) end
    if not size or not interval or not duration or ghost == nil
        or interval < preset.intervalMin or interval > preset.intervalMax then
        return nil, "invalid_pool_settings"
    end
    local allowed, catalogError = propCatalog.getAllowedPropsForDifficulty(difficulty, trackId)
    if not allowed then return nil, catalogError or "prop_catalog_unavailable" end
    local capacity = propPool.createAvailability(ctxt.senderID)
    local totalFree, capacityError = capacity.freeCapacity, capacity.reason
    if capacityError then return nil, capacityError end
    if totalFree == nil or totalFree < size then return nil, "native_vehicle_capacity" end
    return { difficulty = difficulty, poolSize = size, releaseInterval = interval,
        roundDurationSec = duration, propGhostSec = ghost }
end

function M.avalancheCreate(ctxt, trackId, opts)
    if services_ghostTraffic and services_ghostTraffic.isActive() then
        return services_ghostTraffic.refuse(ctxt)
    end
    if not ctxt or not ctxt.sender then return end
    if playerSessions[ctxt.senderID] then return sendTo(ctxt.senderID, "lobby_exists") end
    if playerCleanup[ctxt.senderID] then return sendTo(ctxt.senderID, "prop_cleanup_pending") end
    if services_footballGrid and services_footballGrid.findSessionByParticipant(ctxt.senderID) then
        return sendTo(ctxt.senderID, "football_session_active")
    end
    if not settings.enabled then return sendTo(ctxt.senderID, "mode_disabled") end
    if not validTrackId(trackId) then return sendTo(ctxt.senderID, "invalid_track_id") end
    local map = tostring(services_core.getCurrentMap() or "")
    if map == "" then return sendTo(ctxt.senderID, "map_unavailable") end
    local chosen, optionsError = validateCreateOptions(ctxt, trackId, opts)
    if not chosen then return sendTo(ctxt.senderID, optionsError) end
    local slot = reserveSlot()
    if not slot then return sendTo(ctxt.senderID, "no_spatial_slot") end
    local session = {
        id = UUID(),
        hostID = ctxt.senderID,
        propOwnerID = ctxt.senderID,
        trackId = trackId,
        map = map,
        slot = slot,
        -- Start with the owner-approved four-prop pool. Larger sizes remain an
        -- explicit lobby choice and are still checked by the bounded catalog.
        difficulty = chosen.difficulty or "medium",
        poolSize = chosen.poolSize or 4,
        releaseInterval = chosen.releaseInterval or 3,
        roundDurationSec = chosen.roundDurationSec or propCatalog.roundDurationDefault,
        propGhostSec = chosen.propGhostSec == nil and propCatalog.propGhostDefault or chosen.propGhostSec,
        createdAt = ctxt.time,
        participants = {},
        cleanupPending = {},
    }
    setPhase(session, "LOBBY")
    sessions[session.id] = session
    addParticipant(session, ctxt)
    if services_avalancheCrew and type(services_avalancheCrew.joinCreatedLobby) == "function" then
        services_avalancheCrew.joinCreatedLobby(ctxt, M.avalancheJoin, session.id)
    end
    if sessions[session.id] == session then
        broadcast(session)
        notifyFootballAvailability()
    end
end

function M.avalancheJoin(ctxt, sessionId)
    if services_ghostTraffic and services_ghostTraffic.isActive() then
        return services_ghostTraffic.refuse(ctxt)
    end
    if not ctxt or not ctxt.sender then return end
    local session = sessions[sessionId]
    if not session or session.phase ~= "LOBBY" then
        return sendTo(ctxt.senderID, "lobby_unavailable")
    end
    local joined = playerSessions[ctxt.senderID]
    if joined == session then return sendTo(ctxt.senderID) end
    if joined then return sendTo(ctxt.senderID, "lobby_exists") end
    if playerCleanup[ctxt.senderID] then return sendTo(ctxt.senderID, "prop_cleanup_pending") end
    if services_footballGrid and services_footballGrid.findSessionByParticipant(ctxt.senderID) then
        return sendTo(ctxt.senderID, "football_session_active")
    end
    local capacity = trackCapacity(session.trackId)
    if capacity and participantCount(session) >= capacity then return sendTo(ctxt.senderID, "lobby_full") end
    local map = tostring(services_core.getCurrentMap() or "")
    if map ~= session.map then return sendTo(ctxt.senderID, "wrong_map") end
    addParticipant(session, ctxt)
    broadcast(session)
end

resetRound = function(session, reason, detail)
    logPropFailure("round_reset", session, session and session.propOwnerID,
        "reason=" .. tostring(reason or "unspecified") .. " phase=" .. tostring(session and session.phase)
            .. (detail and (" " .. propDiagnosticText(detail)) or ""))
    beginPropDrain(session)
    -- A reset invalidates every client callback from the just-drained pool, even if the
    -- next round reuses the same membership and vehicle IDs.
    session.epoch = (session.epoch or 0) + 1
    setPhase(session, "LOBBY", reason)
    session.startedAt = nil
    session.propOwnerID, session.propBaselineVIDs = nil, nil
    session.propBaselineReady, session.propsReady, session.propPendingDiagnostic = false, false, nil
    session.winner, session.winnerTimeMs = nil, nil
    session.returnReady, session.resultsDisplayEndsAt, session.returnDeadlineAt = {}, nil, nil
    session.startCount = nil
    session.poolPlan, session.propOwners, session.propReadyOwners, session.poolAssignments = nil, nil, nil, nil
    session.poolReleaseOwners, session.propBaselines = nil, nil
    session.replacementDeadlineAt = nil
    session.replacementGeneration = (session.replacementGeneration or 0) + 1
    session.startBarrier = nil
    clearRoundProgress(session)
    -- The results ACK covers the car. Each client still owns its local
    -- arena until it acknowledges teardown in this lobby and round.
    for id, participant in pairs(session.participants) do
        requireCleanup(session, id)
        participant.status, participant.startSlot, participant.startReady = "WAITING", nil, nil
    end
end

allPoolOwnersReady = function(session)
    for _, ownerID in ipairs(session.propOwners or {}) do
        if session.propReadyOwners[ownerID] ~= true or not propPool.isNativeReady(session, ownerID) then return false end
    end
    return true
end

-- === Round lifecycle, readiness, countdown & active start ===
local function allParticipantsReady(session)
    return session.startBarrier ~= nil
        and session.startBarrier.ready == session.startBarrier.expected
end

local function scheduleCountdown(session)
    if session.phase ~= "COUNTDOWN" or session.countdownEndsAt ~= nil
        or not allPoolOwnersReady(session) or not allParticipantsReady(session) then return false end
    local sessionId, round, epoch = session.id, session.round, session.epoch
    session.countdownGeneration = (session.countdownGeneration or 0) + 1
    local generation = session.countdownGeneration
    session.countdownEndsAt = os.time() + settings.countdownSeconds
    broadcast(session)
    utils_async.delayTask(function()
        if sessions[sessionId] ~= session or session.round ~= round or session.epoch ~= epoch
            or session.countdownGeneration ~= generation or session.phase ~= "COUNTDOWN" then return end
        if not allPoolOwnersReady(session) or not allParticipantsReady(session) then
            session.countdownEndsAt = nil
            broadcast(session)
            return
        end
        setPhase(session, "ACTIVE")
        session.startedAt = session.phaseStartedAt
        session.roundEndsAt = session.startedAt + session.roundDurationSec
        for _, item in ipairs(session.poolPlan or {}) do
            item.releaseAt = session.startedAt + ((item.index - 1) * session.releaseInterval)
            item.status = "RELEASE_SCHEDULED"
        end
        session.startBarrier.state = "RELEASED"
        broadcast(session)
        utils_async.delayTask(function()
            if sessions[sessionId] == session and session.round == round and session.epoch == epoch
                and session.phase == "ACTIVE" then finishTimedOutRound(session) end
        end, session.roundDurationSec, "avalanche-round-timeout-" .. sessionId .. "-" .. round .. "-" .. epoch)
    end, settings.countdownSeconds, "avalanche-countdown-" .. sessionId .. "-" .. round .. "-" .. generation)
    return true
end

local function beginCountdown(session)
    if session.phase == "PREPARING" then
        if not allPoolOwnersReady(session) or not allParticipantsReady(session) then return false end
        setPhase(session, "COUNTDOWN")
        session.startBarrier.state = "COUNTDOWN"
    end
    return scheduleCountdown(session)
end

function M.avalancheStart(ctxt, sessionId)
    if services_ghostTraffic and services_ghostTraffic.isActive() then
        return services_ghostTraffic.refuse(ctxt)
    end
    if not ctxt or not ctxt.sender then return end
    local session = playerSessions[ctxt.senderID]
    if not session or session.id ~= sessionId then return sendTo(ctxt.senderID, "not_in_lobby") end
    if session.hostID ~= ctxt.senderID then return sendTo(ctxt.senderID, "host_only") end
    -- RESULTS belongs to the previous round until its return completes or times out.
    if session.phase ~= "LOBBY" then return sendTo(ctxt.senderID, "round_in_progress") end
    if isSlotDraining(session.slot) then
        return sendTo(ctxt.senderID, "prop_cleanup_pending")
    end
    local capacity = trackCapacity(session.trackId)
    if capacity and participantCount(session) > capacity then return sendTo(ctxt.senderID, "lobby_full") end
    if tostring(services_core.getCurrentMap() or "") ~= session.map then return sendTo(ctxt.senderID, "wrong_map") end
    session.propOwnerID = session.hostID
    session.propBaselineVIDs = nil
    session.propBaselines = {}
    session.propBaselineReady = true
    setPhase(session, "PREPARING")
    session.round = (session.round or 0) + 1
    session.epoch = (session.epoch or 0) + 1
    session.poolGeneration = 1
    session.propsReady = false
    session.propPendingDiagnostic = nil
    session.winner, session.winnerTimeMs = nil, nil
    session.returnReady, session.resultsDisplayEndsAt, session.returnDeadlineAt = {}, nil, nil
    session.countdownEndsAt = nil
    session.preparationEndsAt = os.time() + PROP_PREPARATION_TIMEOUT_SECONDS
    local participants = participantRows(session)
    local plan, owners, planError = propPool.buildPlan(session, participants)
    if not plan or #plan > MAX_PROP_POOL_SIZE then
        setPhase(session, "LOBBY", planError or "prop_catalog_unavailable")
        session.propOwnerID, session.propBaselineVIDs, session.propBaselineReady = nil, nil, false
        session.propBaselines, session.poolPlan, session.propOwners = nil, nil, nil
        session.propReadyOwners, session.poolAssignments, session.poolReleaseOwners = nil, nil, nil
        session.startBarrier, session.countdownEndsAt, session.preparationEndsAt = nil, nil, nil
        return sendTo(ctxt.senderID, planError or "prop_catalog_unavailable")
    end
    session.poolPlan, session.propOwners, session.propReadyOwners, session.poolAssignments = plan, owners, {}, {}
    if type(LogInfo) == "function" then
        pcall(LogInfo, "Avalanche prop code=pool_plan_produced session=" .. tostring(session.id)
            .. " round=" .. tostring(session.round) .. " track=" .. tostring(session.trackId)
            .. " owner=" .. tostring(session.propOwnerID) .. " poolSize=" .. tostring(session.poolSize)
            .. " poolPlanSummary=" .. poolPlanSummary(plan))
    end
    session.poolReleaseOwners = {}
    for _, ownerID in ipairs(owners) do
        session.propReadyOwners[ownerID] = false
        session.poolAssignments[ownerID] = 0
        local owner = services_players.players:find(function(p) return tonumber(p.playerID) == tonumber(ownerID) end)
        local baseline = propPool.captureBaseline(owner)
        if not baseline then session.propBaselineReady = false end
        session.propBaselines[ownerID] = baseline
    end
    if not session.propBaselineReady then
        setPhase(session, "LOBBY", "prop_baseline_unavailable")
        session.propOwnerID, session.propBaselines = nil, nil
        return sendTo(ctxt.senderID, "prop_baseline_unavailable")
    end
    for _, item in ipairs(plan) do
        session.poolAssignments[item.ownerID] = session.poolAssignments[item.ownerID] + 1
    end
    session.startBarrier = { sessionId = session.id, round = session.round, epoch = session.epoch,
        expected = #participants, ready = 0, state = "PREPARING" }
    session.startCount = #participants
    clearRoundProgress(session)
    for slot, row in ipairs(participants) do
        local participant = session.participants[row.playerID]
        participant.status, participant.startSlot, participant.startReady = "RACING", slot, false
    end
    local sessionId, round = session.id, session.round
    broadcast(session)
    utils_async.delayTask(function()
        if sessions[sessionId] == session and session.round == round and session.phase == "PREPARING" then
            local pendingDetail = session.propPendingDiagnostic and propDiagnosticText(session.propPendingDiagnostic)
                or "reason=client_or_pool_not_ready"
            local pendingContext = session.propPendingDiagnostic and session.propPendingDiagnostic.context
            local timeoutCode = not session.propPendingDiagnostic and "prop_readiness_timeout"
                or type(pendingContext) == "table" and pendingContext.reason == "network_registration_pending"
                    and "prop_registration_timeout" or "prop_preparation_timeout"
            logPropFailure(timeoutCode, session, session.propOwnerID,
                pendingDetail .. " timeoutSeconds=" .. tostring(PROP_PREPARATION_TIMEOUT_SECONDS))
            resetRound(session, "preparation_timeout")
            broadcast(session, "preparation_timeout")
        end
    end, PROP_PREPARATION_TIMEOUT_SECONDS, "avalanche-prepare-" .. sessionId .. "-" .. round)
    beginCountdown(session)
end

function M.avalanchePropsReady(ctxt, sessionId, round, ready, diagnostic, epoch, poolGeneration)
    local pending = ready == "pending" and type(diagnostic) == "table" and diagnostic.state == "pending"
    local released = ready == true and type(diagnostic) == "table"
        and diagnostic.stage == "release_command_applied"
    local session = sessions[sessionId]
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId
        or (not isPoolPreparationPhase(session)
            and not (ready == false and session.phase == "ACTIVE")
            and not (released and session.phase == "ACTIVE")
            and not (pending and session.phase == "ACTIVE"))
        or tonumber(round) ~= tonumber(session.round)
        or tonumber(epoch) ~= tonumber(session.epoch)
        or tonumber(poolGeneration) ~= tonumber(session.poolGeneration)
        or session.poolAssignments[ctxt.senderID] == nil then return end
    if released then
        if tonumber(diagnostic.epoch) ~= tonumber(session.epoch) then return end
        session.poolReleaseOwners[ctxt.senderID] = true
        for _, item in ipairs(session.poolPlan) do
            if tonumber(item.ownerID) == tonumber(ctxt.senderID) then item.status = "RELEASE_COMMAND_APPLIED" end
        end
        broadcast(session)
        return
    end
    if type(ready) ~= "boolean" and not pending then return end
    if pending then
        session.propPendingDiagnostic = diagnostic
        return
    end
    if ready ~= true then
        logPropFailure("readiness_ack_received", session, ctxt.senderID,
            "ready=false phase=" .. tostring(session.phase) .. " epoch=" .. tostring(session.epoch)
                .. " serverPlan=" .. poolPlanSummary(session.poolPlan) .. " " .. propDiagnosticText(diagnostic))
        session.propPendingDiagnostic = nil
        resetRound(session, "client_rejected_pool", diagnostic)
        broadcast(session, "props_not_ready")
        return
    end
    if isPoolPreparationPhase(session)
        and not propPool.isNativeReady(session, ctxt.senderID) then
        session.propPendingDiagnostic = { code = "network_registration_pending",
            context = { reason = "network_registration_pending", ownerID = ctxt.senderID } }
        return
    end
    session.propReadyOwners[ctxt.senderID] = true
    for _, item in ipairs(session.poolPlan or {}) do
        if tonumber(item.ownerID) == tonumber(ctxt.senderID) then item.status = "HELD" end
    end
    session.propsReady = true
    for _, ownerID in ipairs(session.propOwners or {}) do
        if session.propReadyOwners[ownerID] ~= true then session.propsReady = false; break end
    end
    session.propPendingDiagnostic = nil
    if session.phase == "COUNTDOWN" and session.propsReady then
        session.replacementDeadlineAt = nil
        session.replacementGeneration = (session.replacementGeneration or 0) + 1
    end
    broadcast(session)
    beginCountdown(session)
end

function M.avalancheStartReady(ctxt, sessionId, round, epoch)
    local session = sessions[sessionId]
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId
        or not isPoolPreparationPhase(session)
        or tonumber(round) ~= tonumber(session.round) or tonumber(epoch) ~= tonumber(session.epoch) then return end
    local participant = session.participants[ctxt.senderID]
    if participant and not participant.startReady then
        participant.startReady = true
        if session.startBarrier and session.startBarrier.round == session.round then
            session.startBarrier.ready = session.startBarrier.ready + 1
        end
        beginCountdown(session)
    end
end

-- === Finish, return, cleanup, leave & disconnect ===
local function allParticipantsReturned(session)
    for playerID in pairs(session.participants) do
        if not session.returnReady or session.returnReady[playerID] ~= true then return false end
    end
    return true
end

local function finishReturnedSession(sessionId, round)
    local session = sessions[sessionId]
    if not session or session.round ~= round or session.phase ~= "RESULTS" then return end
    if os.time() < (session.resultsDisplayEndsAt or 0) then return end
    if allParticipantsReturned(session) then
        resetRound(session)
        broadcast(session)
        return
    end
    if os.time() < (session.returnDeadlineAt or math.huge) then return end
    local ids = {}
    for playerID in pairs(session.participants) do
        requireCleanup(session, playerID)
        ids[#ids + 1] = playerID
    end
    sessions[sessionId] = nil
    for _, playerID in ipairs(ids) do playerSessions[playerID] = nil end
    for _, playerID in ipairs(ids) do sendTo(playerID) end
    publishLobbies()
    notifyFootballAvailability()
end

finishTimedOutRound = function(session)
    local sessionId, round = session.id, session.round
    for _, participant in pairs(session.participants) do
        if participant.status == "RACING" then participant.status = "DNF" end
    end
    session.winner, session.winnerTimeMs = nil, nil
    setPhase(session, "RESULTS", "round_timeout")
    session.returnReady = {}
    session.resultsDisplayEndsAt = os.time() + RESULTS_DISPLAY_SECONDS
    session.returnDeadlineAt = session.resultsDisplayEndsAt + RESULTS_RETURN_TIMEOUT_SECONDS
    beginPropDrain(session)
    broadcast(session)
    utils_async.delayTask(function() finishReturnedSession(sessionId, round) end,
        RESULTS_DISPLAY_SECONDS, "avalanche-results-" .. sessionId .. "-" .. round)
    utils_async.delayTask(function() finishReturnedSession(sessionId, round) end,
        RESULTS_DISPLAY_SECONDS + RESULTS_RETURN_TIMEOUT_SECONDS,
        "avalanche-return-timeout-" .. sessionId .. "-" .. round)
end

function M.avalancheFinish(ctxt, sessionId, round, elapsedMs)
    local session = sessions[sessionId]
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId
        or session.phase ~= "ACTIVE" or round ~= session.round then return end
    local participant = session.participants[ctxt.senderID]
    if not participant or participant.status ~= "RACING" then return end
    if session.roundEndsAt and os.time() >= session.roundEndsAt then
        finishTimedOutRound(session)
        return
    end
    elapsedMs = tonumber(elapsedMs)
    if not elapsedMs or elapsedMs ~= elapsedMs or elapsedMs < 0 or elapsedMs > 3600000 then return end
    participant.status = "FINISHED"
    session.winner = { playerID = participant.playerID, playerName = participant.playerName }
    session.winnerTimeMs = math.floor(elapsedMs)
    setPhase(session, "RESULTS")
    if services_avalancheLeaderboard then
        local ok, recorded = pcall(services_avalancheLeaderboard.recordFinishedRound,
            session.id, session.round, session.trackId, session.difficulty, session.startedAt,
            participant.playerID, participant.playerName, session.winnerTimeMs, os.time())
        if not ok and type(LogError) == "function" then
            pcall(LogError, "Avalanche leaderboard: " .. tostring(recorded))
        end
    end
    session.returnReady = {}
    session.resultsDisplayEndsAt = os.time() + RESULTS_DISPLAY_SECONDS
    session.returnDeadlineAt = session.resultsDisplayEndsAt + RESULTS_RETURN_TIMEOUT_SECONDS
    beginPropDrain(session)
    broadcast(session)
    utils_async.delayTask(function()
        finishReturnedSession(sessionId, round)
    end, RESULTS_DISPLAY_SECONDS, "avalanche-results-" .. sessionId .. "-" .. round)
    utils_async.delayTask(function()
        finishReturnedSession(sessionId, round)
    end, RESULTS_DISPLAY_SECONDS + RESULTS_RETURN_TIMEOUT_SECONDS,
        "avalanche-return-timeout-" .. sessionId .. "-" .. round)
end

function M.avalancheProgress(ctxt, sessionId, round, progress, distanceToFinish)
    local session = sessions[sessionId]
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId
        or session.phase ~= "ACTIVE" or tonumber(round) ~= tonumber(session.round) then return false end
    local participant = session.participants[ctxt.senderID]
    if not participant or participant.status ~= "RACING" then return false end
    local pct = tonumber(progress)
    local dist = tonumber(distanceToFinish)
    if not isFiniteNumber(pct) or pct < 0 or pct > 1
        or not isFiniteNumber(dist) or dist < 0 or dist > PROGRESS_MAX_DISTANCE then
        return false
    end
    local nowSec = os.time()
    local nowMs
    if type(GetCurrentTimeMillis) == "function" then
        local ok, value = pcall(GetCurrentTimeMillis)
        if ok and isFiniteNumber(value) then nowMs = value end
    end
    if nowMs and participant.lastProgressAtMs ~= nil and nowMs - participant.lastProgressAtMs < PROGRESS_RATE_LIMIT_MS then
        return false
    end
    if participant.progressWindowSec == nowSec then
        if (participant.progressWindowCount or 0) >= PROGRESS_MAX_PER_SECOND then return false end
        participant.progressWindowCount = (participant.progressWindowCount or 0) + 1
    else
        participant.progressWindowSec = nowSec
        participant.progressWindowCount = 1
    end
    if nowMs then participant.lastProgressAtMs = nowMs end
    participant.progress = pct
    participant.distanceToFinish = dist
    local _, ranksChanged = computeRanks(session)
    if ranksChanged or session.lastProgressBroadcastSec ~= nowSec then
        session.lastProgressBroadcastSec = nowSec
        broadcast(session)
    end
    return true
end

function M.avalancheReturnReady(ctxt, sessionId, round)
    if not ctxt or not ctxt.sender then return end
    local id = ctxt.senderID
    local session = playerSessions[id]
    if not session or session.id ~= sessionId or round ~= session.round or session.phase ~= "RESULTS" then
        if matchesCleanup(playerCleanup[id], sessionId, round)
            or matchesCleanup(cleanupReceipts[id], sessionId, round) then sendTo(id) end
        return
    end
    local changed = session.returnReady[id] ~= true
    session.returnReady[id] = true
    if allParticipantsReturned(session) and os.time() >= (session.resultsDisplayEndsAt or math.huge) then
        finishReturnedSession(sessionId, round)
    elseif changed then
        broadcast(session)
    end
end

function M.avalancheCleanupReady(ctxt, sessionId, round, ticket)
    if not ctxt or not ctxt.sender then return end
    local id = ctxt.senderID
    local cleanup = playerCleanup[id]
    if not matchesCleanup(cleanup, sessionId, round) or cleanup.ticket ~= ticket then
        local receipt = cleanupReceipts[id]
        if matchesCleanup(receipt, sessionId, round) and receipt.ticket == ticket then sendTo(id) end
        return
    end
    releaseCleanup(id, cleanup)
    cleanupReceipts[id] = cleanup
    local session = cleanup.session
    local unblocked = sessions[sessionId] == session and session.phase == "LOBBY"
        and not next(session.cleanupPending)
    local slotFreed = slotCleanup[session.slot] == nil
    if unblocked then
        broadcast(session)
    elseif slotFreed then
        publishLobbies()
        notifyFootballAvailability()
    end
    if not unblocked or playerSessions[id] ~= session then sendTo(id) end
end

local function removeParticipant(session, playerID, disconnected)
    local wasPoolOwner = session.poolAssignments
        and session.poolAssignments[tonumber(playerID) or playerID] ~= nil
    if not disconnected and (session.phase ~= "LOBBY" or not session.round) then
        requireCleanup(session, playerID)
    end
    playerSessions[playerID] = nil
    local wasHost = session.hostID == playerID
    session.participants[playerID] = nil
    if participantCount(session) == 0 then
        beginPropDrain(session)
        sessions[session.id] = nil
    elseif wasHost then
        local ids = {}
        for id in pairs(session.participants) do ids[#ids + 1] = id end
        table.sort(ids)
        session.hostID = ids[1]
        session.propOwnerID = nil
        session.propBaselineVIDs = nil
        session.propBaselineReady = false
        session.propsReady = false
        if isPoolPreparationPhase(session) or session.phase == "ACTIVE" then
            -- The new host needs a fresh prop pool before starting a round.
            resetRound(session)
        end
    elseif isPoolPreparationPhase(session) then
        -- Membership changes invalidate the owner plan and all barrier acknowledgements.
        resetRound(session)
    elseif session.phase == "ACTIVE" and wasPoolOwner then
        -- A live pool owner cannot leave a partial race behind. Cancel, drain every
        -- remaining local pool, and advance epoch before accepting another round.
        resetRound(session)
    elseif session.phase == "ACTIVE" then
        for _, participant in pairs(session.participants) do
            if participant.status == "RACING" then
                computeRanks(session)
                return true
            end
        end
        resetRound(session)
    end
    return true
end

function M.avalancheLeave(ctxt, sessionId, membershipGeneration)
    if not ctxt or not ctxt.sender then return end
    local session = playerSessions[ctxt.senderID]
    local participant = session and session.participants[ctxt.senderID]
    local generation = tonumber(membershipGeneration)
    if not participant or session.id ~= sessionId
        or generation == nil or generation ~= participant.membershipGeneration then
        -- A repeated Leave is also the client's acknowledgement probe. Always
        -- return its current state, but never apply an older membership's intent.
        return sendTo(ctxt.senderID)
    end
    removeParticipant(session, ctxt.senderID)
    sendTo(ctxt.senderID)
    broadcast(session)
    if sessions[session.id] == nil then notifyFootballAvailability() end
end

function M.onPlayerJoin(playerID)
    if type(playerID) == "number" then
        sendTo(playerID)
        publishLobbies(playerID)
    end
end

function M.onPlayerDisconnect(playerID)
    local cleanup = playerCleanup[playerID]
    if cleanup then releaseCleanup(playerID, cleanup) end
    cleanupReceipts[playerID] = nil
    local session = playerSessions[playerID]
    if session then
        removeParticipant(session, playerID, true)
        broadcast(session)
        if sessions[session.id] == nil then notifyFootballAvailability() end
    elseif cleanup and sessions[cleanup.session.id] == cleanup.session then
        broadcast(cleanup.session)
    elseif cleanup and slotCleanup[cleanup.session.slot] == nil then
        publishLobbies()
        notifyFootballAvailability()
    end
end

function M.onSlowUpdate()
    if pruneDrainingSlots(os.time()) then
        publishLobbies()
        notifyFootballAvailability()
    end
end

function M.clearForMapChange()
    sessions, playerSessions, drainingSlots = {}, {}, {}
    slotCleanup, playerCleanup, cleanupReceipts = {}, {}, {}
    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "avalancheState", buildSessionSnapshot())
    publishLobbies()
    notifyFootballAvailability()
end

function M.onInit()
    if services_vehicles and type(services_vehicles.addModeOwnedSpawnPredicate) == "function" then
        services_vehicles.addModeOwnedSpawnPredicate(function(player, jbeam, vehData, vehID)
            return propPool.reserveNativeSpawn(player and playerSessions[player.playerID], player, jbeam, vehData, vehID)
        end)
        services_vehicles.addModeOwnedSpawnDenyPredicate(function(player, _, _, vehID)
            return propPool.hasDuplicateVID(player and playerSessions[player.playerID], player, vehID)
        end)
    end
    communications_rx.addHandler("avalancheCreate", M.avalancheCreate)
    communications_rx.addHandler("avalancheJoin", M.avalancheJoin)
    communications_rx.addHandler("avalancheStart", M.avalancheStart)
    communications_rx.addHandler("avalancheStartReady", M.avalancheStartReady)
    communications_rx.addHandler("avalancheFinish", M.avalancheFinish)
    communications_rx.addHandler("avalancheProgress", M.avalancheProgress)
    communications_rx.addHandler("avalancheReturnReady", M.avalancheReturnReady)
    communications_rx.addHandler("avalancheCleanupReady", M.avalancheCleanupReady)
    communications_rx.addHandler("avalancheLeave", M.avalancheLeave)
    communications_rx.addHandler("avalancheStateRequest", M.avalancheStateRequest)
    communications_rx.addHandler("avalancheSetTrack", M.avalancheSetTrack)
    communications_rx.addHandler("avalancheSetPool", M.avalancheSetPool)
    communications_rx.addHandler("avalanchePropsReady", M.avalanchePropsReady)
end

return M
