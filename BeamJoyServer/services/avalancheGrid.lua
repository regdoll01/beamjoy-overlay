local M = { dependencies = { "services_avalancheCrew", "services_vehicles", "utils_activityBounds" } }

local resetWhitelist = { "rocks", "Puck", "steel_coil", "tirestacks", "ball", "blockwall", "engine_props" }
-- The model/config are confirmed by the read-only Prop catalogue and match Avalanche's upstream
-- reset whitelist. Pool size is deliberately small and independent of global MaxCars limits.
local PROP_POOL_SIZE = 4
local PROP_MODEL, PROP_CONFIG = "rocks", "rock2"
local settings, availableTracks, enabledTracks
local sessions, playerSessions = {}, {}
-- A slot outlives its lobby while a connected client still owns its geometry.
local slotCleanup, playerCleanup, cleanupReceipts = {}, {}, {}
local cleanupSequence = 0
local membershipSequence = 0
local snapshotSequence = 0
local slotOffsets = { 0, 2600 }
-- Match the Runner's bounded wait for BeamMP's spawn echo before deleting props.
local PROP_DRAIN_SECONDS = 5
local RESULTS_DISPLAY_SECONDS = 5
local RESULTS_RETURN_TIMEOUT_SECONDS = 20
local drainingSlots = {}

local function boundedDiagnosticValue(value)
    local rendered = tostring(value):gsub("[%c]", " ")
    return rendered:sub(1, 160)
end

local function propDiagnosticText(diagnostic)
    if type(diagnostic) ~= "table" then return "legacy_unspecified" end
    local code = type(diagnostic.code) == "string" and diagnostic.code:match("^[%w_%-]+$")
        and diagnostic.code:sub(1, 64) or "invalid_diagnostic"
    local context = type(diagnostic.context) == "table" and diagnostic.context or {}
    local fields = {}
    local count = 0
    for key, value in pairs(context) do
        if count < 12 and type(key) == "string" and key:match("^[%w_]+$")
            and (type(value) == "string" or type(value) == "number" or type(value) == "boolean") then
            fields[#fields + 1] = key .. "=" .. boundedDiagnosticValue(value)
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

local function isSlotDraining(slot)
    local releaseAt = drainingSlots[slot]
    return slotCleanup[slot] ~= nil or (releaseAt ~= nil and os.time() < releaseAt)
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

local function participantRows(session)
    local rows = {}
    if not session then return rows end
    for _, participant in pairs(session.participants) do
        rows[#rows + 1] = {
            playerID = participant.playerID,
            playerName = participant.playerName,
            status = participant.status,
            startSlot = participant.startSlot,
            membershipGeneration = participant.membershipGeneration,
        }
    end
    table.sort(rows, function(a, b) return a.playerID < b.playerID end)
    return rows
end

local function snapshot(session, errorCode, playerID)
    local currentMap = tostring(services_core.getCurrentMap() or "")
    snapshotSequence = snapshotSequence + 1
    local cleanup = playerCleanup[playerID]
    local cleanupPending = session and session.phase == "LOBBY" and next(session.cleanupPending) ~= nil or false
    if not cleanup and cleanupPending then
        local receipt = cleanupReceipts[playerID]
        if receipt and receipt.session == session and receipt.round == (session.round or 0) then cleanup = receipt end
    end
    local out = {
        sequence = snapshotSequence,
        active = session ~= nil,
        sessionId = session and session.id or nil,
        phase = session and session.phase or "INACTIVE",
        trackId = session and session.trackId or nil,
        map = session and session.map or nil,
        hostID = session and session.hostID or nil,
        propOwnerID = session and (session.propOwnerID or false) or false,
        propPoolSize = PROP_POOL_SIZE,
        propsReady = session and session.propsReady == true or false,
        cleanupPending = cleanupPending,
        awaitingCleanup = playerCleanup[playerID] ~= nil,
        cleanupSessionId = cleanup and cleanup.session.id or nil,
        cleanupRound = cleanup and cleanup.round or nil,
        cleanupTicket = cleanup and cleanup.ticket or nil,
        participants = participantRows(session),
        offsetX = session and slotOffsets[session.slot] or nil,
        startCount = session and session.startCount or nil,
        maxParticipants = session and trackCapacity(session.trackId) or nil,
        availableTracks = enabledTracks,
        resetWhitelist = resetWhitelist,
        settings = settings,
        countdownEndsAt = session and session.countdownEndsAt or nil,
        round = session and session.round or 0,
        winner = session and session.winner or nil,
        winnerTimeMs = session and session.winnerTimeMs or nil,
        serverTime = os.time(),
        currentMap = currentMap,
    }
    if errorCode then out.errorCode = errorCode end
    return out
end

local function sendTo(id, errorCode)
    communications_tx.sendToPlayer(id, "avalancheState", snapshot(playerSessions[id], errorCode, id))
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
            }
        end
    end
    table.sort(lobbies, function(a, b) return a.sessionId < b.sessionId end)
    communications_tx.sendToPlayer(target or communications_tx.ALL_PLAYERS, "avalancheLobbies", {
        lobbies = lobbies, availableTracks = enabledTracks, settings = settings,
    })
end

local function broadcast(session, errorCode)
    for id in pairs(session.participants) do sendTo(id, errorCode) end
    publishLobbies()
end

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

--- Native services_vehicles mode-owned cap exception. BeamMP still enforces its global MaxCars;
--- this only excludes up to four NEW Avalanche pool props from BeamJoy's per-player cap during
--- countdown. Ordinary rocks already registered at round start are baselined and never consume
--- pool slots. The native callback has no reliable source marker, so the exception is deliberately
--- restricted to the assigned prop owner, COUNTDOWN, the exact model, and the four-entry bound.
--- The native ServerVehicleConfig has no guaranteed factory-config key, so config is checked only
--- when explicitly present.
local function namedPropConfig(vehData)
    if type(vehData) == "table" then
        local vcf = type(vehData.vcf) == "table" and vehData.vcf or nil
        local namedConfig = vehData.configName or vehData.configurationName or
            (vcf and (vcf.configName or vcf.configurationName))
        if type(namedConfig) == "string" then return namedConfig end
    end
end

local function vehicleID(v, key)
    return tonumber(v and v.vehicleID) or tonumber(key)
end

local function snapshotPropBaseline(player)
    local vehicles = player and player.vehicles
    if type(vehicles) ~= "table" then return nil end
    local baseline = {}
    local function add(v, key)
        local id = vehicleID(v, key)
        if id and v and not v.isAi and v.jbeam == PROP_MODEL then baseline[id] = true end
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
        if id and not (baseline and baseline[id]) and v and not v.isAi and v.jbeam == PROP_MODEL then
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

function M.avalancheSetTrack(ctxt, sessionId, trackId)
    if not ctxt or not ctxt.sender then return end
    local session = playerSessions[ctxt.senderID]
    if not session or session.id ~= sessionId or session.hostID ~= ctxt.senderID
        or session.phase ~= "LOBBY" or not validTrackId(trackId) then return end
    local capacity = trackCapacity(trackId)
    if capacity and participantCount(session) > capacity then return sendTo(ctxt.senderID, "lobby_full") end
    session.trackId = trackId
    broadcast(session)
end

local function isModeOwnedAvalancheProp(player, jbeam, vehData, vehID)
    local session = player and playerSessions[player.playerID]
    if not player or jbeam ~= PROP_MODEL or not session or player.playerID ~= session.propOwnerID
        or session.phase ~= "COUNTDOWN" or session.propsReady == true
        or session.propBaselineReady ~= true or type(session.propBaselineVIDs) ~= "table" then return false end
    local namedConfig = namedPropConfig(vehData)
    if namedConfig and namedConfig ~= PROP_CONFIG then return false end
    local id = tonumber(vehID)
    if not id then return false end
    local baseline = session.propBaselineVIDs
    if baseline[id] then return false end
    local current = player.vehicles and player.vehicles[id]
    if current and not current.isAi and current.jbeam == PROP_MODEL then return true end
    local count = countNewPoolProps(player, baseline)
    return count < PROP_POOL_SIZE
end

--- A real BeamMP deletion callback retires a baseline VID only when the current owner and the
--- registered entry still match. This is necessary because BeamMP may reuse local vehicle IDs.
---@param playerID integer
---@param vehID integer
---@param registered table? current BeamJoy registry entry captured before vehicles.lua removes it
function M.onNativeVehicleDeleted(playerID, vehID, registered)
    local id = tonumber(vehID)
    local session = M.findSessionByParticipant(playerID)
    local ownerID = session and tonumber(session.propOwnerID)
    if not id or ownerID == nil or tonumber(playerID) ~= ownerID
        or type(registered) ~= "table" or registered.jbeam ~= PROP_MODEL
        or tonumber(registered.vehicleID) ~= id then return end
    local baseline = session.propBaselineVIDs
    if type(baseline) == "table" then baseline[id] = nil end
end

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

function M.avalancheCreate(ctxt, trackId)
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
    local slot = reserveSlot()
    if not slot then return sendTo(ctxt.senderID, "no_spatial_slot") end
    local session = {
        id = UUID(),
        hostID = ctxt.senderID,
        propOwnerID = ctxt.senderID,
        trackId = trackId,
        map = map,
        slot = slot,
        phase = "LOBBY",
        createdAt = ctxt.time,
        participants = {},
        cleanupPending = {},
    }
    sessions[session.id] = session
    addParticipant(session, ctxt)
    if services_avalancheCrew and type(services_avalancheCrew.joinCreatedLobby) == "function" then
        services_avalancheCrew.joinCreatedLobby(ctxt, M.avalancheJoin, session.id)
    end
    if sessions[session.id] == session then broadcast(session) end
end

function M.avalancheJoin(ctxt, sessionId)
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

local function resetRound(session)
    beginPropDrain(session)
    session.phase = "LOBBY"
    session.countdownEndsAt, session.startedAt = nil, nil
    session.propOwnerID, session.propBaselineVIDs = nil, nil
    session.propBaselineReady, session.propsReady, session.propPendingDiagnostic = false, false, nil
    session.winner, session.winnerTimeMs = nil, nil
    session.returnReady, session.resultsDisplayEndsAt, session.returnDeadlineAt = {}, nil, nil
    session.startCount = nil
    -- The results ACK covers the car. Each client still owns its local
    -- arena until it acknowledges teardown in this lobby and round.
    for id, participant in pairs(session.participants) do
        requireCleanup(session, id)
        participant.status, participant.startSlot, participant.startReady = "WAITING", nil, nil
    end
end

function M.avalancheStart(ctxt, sessionId)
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
    local owner = services_players.players:find(function(p) return p.playerID == session.propOwnerID end)
    session.propBaselineVIDs = snapshotPropBaseline(owner)
    session.propBaselineReady = session.propBaselineVIDs ~= nil
    session.phase = "COUNTDOWN"
    session.round = (session.round or 0) + 1
    session.propsReady = false
    session.propPendingDiagnostic = nil
    session.winner, session.winnerTimeMs = nil, nil
    session.returnReady, session.resultsDisplayEndsAt, session.returnDeadlineAt = {}, nil, nil
    session.countdownEndsAt = os.time() + settings.countdownSeconds
    local participants = participantRows(session)
    session.startCount = #participants
    for slot, row in ipairs(participants) do
        local participant = session.participants[row.playerID]
        participant.status, participant.startSlot, participant.startReady = "RACING", slot, false
    end
    local sessionId, round = session.id, session.round
    broadcast(session)
    utils_async.delayTask(function()
        if sessions[sessionId] == session and session.round == round and session.phase == "COUNTDOWN" then
            if not session.propsReady then
                local pendingDetail = session.propPendingDiagnostic and propDiagnosticText(session.propPendingDiagnostic)
                    or "reason=no_ready_ack"
                local pendingContext = session.propPendingDiagnostic and session.propPendingDiagnostic.context
                local timeoutCode = not session.propPendingDiagnostic and "prop_readiness_timeout"
                    or type(pendingContext) == "table" and pendingContext.reason == "network_registration_pending"
                        and "prop_registration_timeout" or "prop_preparation_timeout"
                logPropFailure(timeoutCode, session, session.propOwnerID,
                    pendingDetail .. " countdownSeconds=" .. tostring(settings.countdownSeconds))
                resetRound(session)
                broadcast(session, "props_not_ready")
                return
            end
            local readyCount = 0
            for _, participant in pairs(session.participants) do
                if participant.startReady then
                    readyCount = readyCount + 1
                else
                    participant.status = "WAITING"
                end
            end
            if readyCount == 0 then
                resetRound(session)
                broadcast(session, "spawn_failed")
                return
            end
            session.phase = "ACTIVE"
            session.startedAt = os.time()
            session.countdownEndsAt = nil
            broadcast(session)
        end
    end, settings.countdownSeconds, "avalanche-countdown-" .. sessionId .. "-" .. round)
end

function M.avalanchePropsReady(ctxt, sessionId, round, ready, diagnostic)
    local pending = ready == "pending" and type(diagnostic) == "table" and diagnostic.state == "pending"
    if type(ready) ~= "boolean" and not pending then return end
    local session = sessions[sessionId]
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId
        or (session.phase ~= "COUNTDOWN" and not (ready == false and session.phase == "ACTIVE")
            and not (pending and session.phase == "ACTIVE"))
        or tonumber(round) ~= tonumber(session.round)
        or ctxt.senderID ~= session.propOwnerID then return end
    if pending then
        session.propPendingDiagnostic = diagnostic
        return
    end
    if ready ~= true then
        logPropFailure("client_rejected_pool", session, ctxt.senderID, propDiagnosticText(diagnostic))
        session.propPendingDiagnostic = nil
        resetRound(session)
        broadcast(session, "props_not_ready")
        return
    end
    session.propsReady = true
    session.propPendingDiagnostic = nil
    broadcast(session)
end

function M.avalancheStartReady(ctxt, sessionId, round)
    local session = sessions[sessionId]
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId
        or session.phase ~= "COUNTDOWN" or round ~= session.round then return end
    local participant = session.participants[ctxt.senderID]
    if participant then participant.startReady = true end
end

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
end

function M.avalancheFinish(ctxt, sessionId, round, elapsedMs)
    local session = sessions[sessionId]
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId
        or session.phase ~= "ACTIVE" or round ~= session.round then return end
    local participant = session.participants[ctxt.senderID]
    if not participant or participant.status ~= "RACING" then return end
    elapsedMs = tonumber(elapsedMs)
    if not elapsedMs or elapsedMs ~= elapsedMs or elapsedMs < 0 or elapsedMs > 3600000 then return end
    participant.status = "FINISHED"
    session.winner = { playerID = participant.playerID, playerName = participant.playerName }
    session.winnerTimeMs = math.floor(elapsedMs)
    session.phase = "RESULTS"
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

function M.avalancheReturnReady(ctxt, sessionId, round)
    if not ctxt or not ctxt.sender then return end
    local id = ctxt.senderID
    local session = playerSessions[id]
    if not session or session.id ~= sessionId or round ~= session.round or session.phase ~= "RESULTS" then
        if matchesCleanup(playerCleanup[id], sessionId, round)
            or matchesCleanup(cleanupReceipts[id], sessionId, round) then sendTo(id) end
        return
    end
    session.returnReady[id] = true
    if allParticipantsReturned(session) and os.time() >= (session.resultsDisplayEndsAt or math.huge) then
        finishReturnedSession(sessionId, round)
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
    if unblocked then broadcast(session) end
    if not unblocked or playerSessions[id] ~= session then sendTo(id) end
end

local function removeParticipant(session, playerID, disconnected)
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
        if session.phase == "COUNTDOWN" or session.phase == "ACTIVE" then
            -- The new host needs a fresh prop pool before starting a round.
            resetRound(session)
        end
    elseif session.phase == "ACTIVE" then
        for _, participant in pairs(session.participants) do
            if participant.status == "RACING" then return true end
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
    elseif cleanup and sessions[cleanup.session.id] == cleanup.session then
        broadcast(cleanup.session)
    end
end

function M.clearForMapChange()
    sessions, playerSessions, drainingSlots = {}, {}, {}
    slotCleanup, playerCleanup, cleanupReceipts = {}, {}, {}
    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "avalancheState", snapshot())
    publishLobbies()
end

function M.onInit()
    if services_vehicles and type(services_vehicles.addModeOwnedSpawnPredicate) == "function" then
        services_vehicles.addModeOwnedSpawnPredicate(isModeOwnedAvalancheProp)
    end
    communications_rx.addHandler("avalancheCreate", M.avalancheCreate)
    communications_rx.addHandler("avalancheJoin", M.avalancheJoin)
    communications_rx.addHandler("avalancheStart", M.avalancheStart)
    communications_rx.addHandler("avalancheStartReady", M.avalancheStartReady)
    communications_rx.addHandler("avalancheFinish", M.avalancheFinish)
    communications_rx.addHandler("avalancheReturnReady", M.avalancheReturnReady)
    communications_rx.addHandler("avalancheCleanupReady", M.avalancheCleanupReady)
    communications_rx.addHandler("avalancheLeave", M.avalancheLeave)
    communications_rx.addHandler("avalancheStateRequest", M.avalancheStateRequest)
    communications_rx.addHandler("avalancheSetTrack", M.avalancheSetTrack)
    communications_rx.addHandler("avalanchePropsReady", M.avalanchePropsReady)
end

return M
