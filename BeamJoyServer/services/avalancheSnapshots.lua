local M = { dependencies = { "services_avalancheCatalog" } }

local propCatalog = require("services/avalancheCatalog")

local function boundedDiagnosticValue(value, limit)
    local rendered = tostring(value):gsub("[%c]", " ")
    return rendered:sub(1, limit or 160)
end

local function isFiniteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

function M.participantRows(session)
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

function M.session(session, errorCode, view)
    local cleanup, cleanupPending = view.cleanup, view.cleanupPending
    local participants = view.participants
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
    local out = {
        sequence = view.sequence,
        snapshotVersion = 1,
        phaseStartedAt = session and session.phaseStartedAt or nil,
        propCounts = view.propCounts,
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
        poolAvailability = view.poolAvailability,
        -- Idle viewers only: native vehicle slots the future host would have for the pool.
        createAvailability = view.createAvailability,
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
        awaitingCleanup = view.awaitingCleanup,
        cleanupSessionId = cleanup and cleanup.session.id or nil,
        cleanupRound = cleanup and cleanup.round or nil,
        cleanupTicket = cleanup and cleanup.ticket or nil,
        participants = participants,
        offsetX = view.offsetX,
        startCount = session and session.startCount or nil,
        maxParticipants = view.capacity,
        availableTracks = view.enabledTracks,
        resetWhitelist = view.resetWhitelist,
        settings = view.settings,
        countdownEndsAt = session and session.phase == "COUNTDOWN" and session.countdownEndsAt or nil,
        startedAt = session and session.startedAt or nil,
        round = session and session.round or 0,
        epoch = session and session.epoch or 0,
        winner = session and session.winner or nil,
        winnerTimeMs = session and session.winnerTimeMs or nil,
        serverTime = view.serverTime,
        currentMap = view.currentMap,
    }
    if errorCode then out.errorCode = errorCode end
    return out
end

function M.lobbies(sessions, trackCapacity)
    local lobbies = {}
    for _, session in pairs(sessions) do
        if session.phase == "LOBBY" then
            local participants = M.participantRows(session)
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
    return lobbies
end

return M
