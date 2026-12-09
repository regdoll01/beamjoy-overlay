local M = { state = { active = false } }
local runner = require("ge/extensions/beamjoy/avalancheRunner")
local resetDebounce = {}
local lastSessionId
local currentRound
local roundStartedAtMs
local finishReported
local propAckKey, propAckValue
local startReadyReported
local returnReadyReportedAtMs
local pendingReturnSnapshot
local pendingReturnSource
local pendingReturnStartedAtMs
local RETURN_WAIT_TIMEOUT_MS = 25000
local completedTrackSessionId
local cleanupRetryAtMs, cleanupRetryDelayMs = 0, 250
local CLEANUP_RETRY_MAX_MS = 5000
local lobbyList = {}
local lastSnapshotSequence = 0

local function getSelfParticipant(state)
    local ok, selfName = pcall(function() return MPConfig.getNickname() end)
    if not ok or type(selfName) ~= "string" then return nil end
    for _, participant in ipairs((state and state.participants) or {}) do
        if participant.playerName == selfName then return participant end
    end
end

local function isRacingParticipant()
    if not M.state or (M.state.phase ~= "COUNTDOWN" and M.state.phase ~= "ACTIVE") then return false end
    local participant = getSelfParticipant(M.state)
    return participant ~= nil and participant.status == "RACING"
end
local function push()
    M.state.lobbies = lobbyList
    beamjoy_communications_ui.send("BJAvalancheState", M.state)
end
local function notifyState()
    push()
    if extensions and type(extensions.hook) == "function" then
        pcall(extensions.hook, "onBJAvalancheState", M.state)
    end
end
local function updatePropsAndReport(silent)
    local state = M.state
    -- A previous session may still own an object while its teardown is retrying.
    -- Never interpret that missing current-session track as a prop readiness failure.
    if not runner.isTrackReady(state) then return false, { code = "track_unavailable" } end
    local previousError = state.runtimeErrorCode
    local ok, result = runner.updateProps(state)
    local self = getSelfParticipant(state)
    local owner = self and tonumber(state.propOwnerID) ~= nil and
        tonumber(state.propOwnerID) == tonumber(self.playerID)
    if owner and (state.phase == "COUNTDOWN" or state.phase == "ACTIVE") then
        local key = tostring(state.sessionId) .. ":" .. tostring(state.round)
        if state.phase == "COUNTDOWN" and ok and (propAckKey ~= key or propAckValue ~= true) then
            propAckKey, propAckValue = key, true
            beamjoy_communications.send("avalanchePropsReady", state.sessionId, state.round, true)
        elseif not ok and result and result.code ~= "prop_sync_pending" and
            (propAckKey ~= key or propAckValue ~= false) then
            propAckKey, propAckValue = key, false
            beamjoy_communications.send("avalanchePropsReady", state.sessionId, state.round, false)
        end
    else
        propAckKey, propAckValue = nil, nil
    end
    if not ok and result and result.code ~= "prop_sync_pending" and result.code ~= "track_unavailable" then
        state.runtimeErrorCode = result.code == "prop_pool_lost" and "prop_spawn_failed" or result.code
    end
    if not silent and previousError ~= state.runtimeErrorCode then push() end
    return ok, result
end
local function returnAfterResults()
    if not M.state or M.state.phase ~= "RESULTS" then return end
    local ok, result = runner.returnToSavedPosition(M.state)
    if not ok then
        M.state.runtimeErrorCode = result and result.code or "return_failed"
        return
    end
    M.state.runtimeErrorCode = nil
    local now = type(GetCurrentTimeMillis) == "function" and GetCurrentTimeMillis() or 0
    if not returnReadyReportedAtMs or now - returnReadyReportedAtMs >= 1000 then
        returnReadyReportedAtMs = now
        beamjoy_communications.send("avalancheReturnReady", M.state.sessionId, M.state.round)
    end
end
local function applySnapshot(state, skipReturn)
    if pendingReturnSnapshot then
        pendingReturnSnapshot = state
        return
    end
    local previousState = M.state
    -- Round cancellation, leaving, and normal return all restore the car before the
    -- runner tears down the route. Keep the one incoming snapshot pending if the car
    -- is temporarily unavailable; the server may not send it again.
    local needsReturn = type(previousState) == "table" and previousState.active == true
        and (previousState.phase == "COUNTDOWN" or previousState.phase == "ACTIVE" or previousState.phase == "RESULTS")
        and (state.active ~= true or state.phase == "LOBBY" or
            (state.sessionId == previousState.sessionId and state.round ~= previousState.round))
    if needsReturn and not skipReturn then
        local returned, result = runner.returnToSavedPosition(previousState)
        if not returned then
            LogError("beamjoy_avalanche: failed to restore vehicle before round teardown: " ..
                tostring(result and result.code or "unknown"))
            if not pendingReturnSnapshot then
                pendingReturnSource = previousState
                pendingReturnStartedAtMs = GetCurrentTimeMillis()
            end
            pendingReturnSnapshot = state
            M.state.runtimeErrorCode = result and result.code or "return_failed"
            return
        end
    end
    -- All cleanup attempts share one backoff. Network snapshots can arrive much
    -- faster than onUpdate ticks (including UI state refreshes), so they must not
    -- turn a transient removePrefab/removeTrack failure into a retry storm.
    local now = type(GetCurrentTimeMillis) == "function" and GetCurrentTimeMillis() or 0
    local cleanupRetryPending = type(M.state) == "table"
        and M.state.runtimeErrorCode == "cleanup_failed"
    local deferCleanup = cleanupRetryPending and now < cleanupRetryAtMs
    pendingReturnSnapshot = nil
    pendingReturnSource, pendingReturnStartedAtMs = nil, nil
    M.state = state
    if previousState and previousState.phase == "RESULTS" and state.phase == "LOBBY"
        and previousState.sessionId == state.sessionId then
        completedTrackSessionId = previousState.sessionId
    end
    if state.phase == "LOBBY" and state.sessionId == completedTrackSessionId then
        M.state.cleanupTrack = true
    elseif state.phase == "COUNTDOWN" then
        completedTrackSessionId = nil
    end
    if extensions and type(extensions.hook) == "function" then
        pcall(extensions.hook, "onBJScenarioChanged")
    end
    -- Runtime route is derived locally; never trust a wire/UI-provided snapshot.
    M.state.runtimeRoute = nil
    local mapOk, clientMap = pcall(function() return getCurrentLevelIdentifier and getCurrentLevelIdentifier() end)
    M.state.clientMap = mapOk and type(clientMap) == "string" and clientMap or nil
    local sessionChanged = M.state.sessionId ~= lastSessionId
    if sessionChanged or M.state.round ~= currentRound or not M.state.active then resetDebounce = {} end
    lastSessionId = M.state.sessionId
    if sessionChanged or M.state.round ~= currentRound then
        currentRound = M.state.round
        roundStartedAtMs, finishReported, startReadyReported = nil, false, false
    end
    if M.state.phase == "ACTIVE" and not roundStartedAtMs then
        roundStartedAtMs = GetCurrentTimeMillis()
    end
    if M.state.phase ~= "RESULTS" then returnReadyReportedAtMs = nil end
    M.state.runtimeErrorCode = deferCleanup and "cleanup_failed" or nil
    if deferCleanup then
        M.state.runtimeRoute = nil
        notifyState()
        return
    end
    local ok, result = runner.apply(M.state)
    if ok and M.state.cleanupTrack ~= true then M.state.cleanupTrack = nil end
    if not ok then
        resetDebounce = {}
        M.state.runtimeErrorCode = result and result.code or "track_load_failed"
        if M.state.runtimeErrorCode == "cleanup_failed" then
            cleanupRetryAtMs = now + cleanupRetryDelayMs
            cleanupRetryDelayMs = math.min(cleanupRetryDelayMs * 2, CLEANUP_RETRY_MAX_MS)
        end
    else
        cleanupRetryAtMs, cleanupRetryDelayMs = 0, 250
    end
    if ok then updatePropsAndReport(true) end
    if ok and M.state.phase == "RESULTS" then returnAfterResults() end
    M.state.runtimeRoute = ok and runner.getRouteSnapshot() or nil
    notifyState()
end
local function onState(state)
    if type(state) ~= "table" or type(state.sequence) ~= "number"
        or state.sequence <= lastSnapshotSequence then return end
    lastSnapshotSequence = state.sequence
    applySnapshot(state)
end

function M.onUpdate()
    if pendingReturnSnapshot then
        local returned, result = runner.returnToSavedPosition(pendingReturnSource)
        if returned then
            local pending = pendingReturnSnapshot
            pendingReturnSnapshot = nil
            pendingReturnSource, pendingReturnStartedAtMs = nil, nil
            applySnapshot(pending, true)
        elseif result and M.state.runtimeErrorCode ~= result.code then
            M.state.runtimeErrorCode = result.code
            push()
        end
        if pendingReturnSnapshot and GetCurrentTimeMillis() - pendingReturnStartedAtMs < RETURN_WAIT_TIMEOUT_MS then return end
        if pendingReturnSnapshot then
            local pending = pendingReturnSnapshot
            pendingReturnSnapshot = nil
            pendingReturnSource, pendingReturnStartedAtMs = nil, nil
            LogError("beamjoy_avalanche: return wait expired; releasing pending snapshot")
            applySnapshot(pending, true)
            return
        end
    end
    if M.state.runtimeErrorCode == "cleanup_failed" and GetCurrentTimeMillis() >= cleanupRetryAtMs then
        local ok, result = runner.apply(M.state)
        if ok then
            cleanupRetryAtMs, cleanupRetryDelayMs = 0, 250
            M.state.runtimeErrorCode = nil
            M.state.runtimeRoute = runner.getRouteSnapshot()
            push()
        else
            cleanupRetryAtMs = GetCurrentTimeMillis() + cleanupRetryDelayMs
            cleanupRetryDelayMs = math.min(cleanupRetryDelayMs * 2, CLEANUP_RETRY_MAX_MS)
        end
    end
    if M.state.phase == "COUNTDOWN" or M.state.phase == "ACTIVE" or M.state.phase == "RESULTS" then
        updatePropsAndReport()
    elseif M.state.runtimeErrorCode ~= "cleanup_failed"
        and (M.state.active ~= true or M.state.cleanupTrack == true) then
        local ok, result = runner.apply(M.state)
        if not ok and result and M.state.runtimeErrorCode ~= result.code then
            M.state.runtimeErrorCode = result.code
            if result.code == "cleanup_failed" then
                cleanupRetryAtMs = GetCurrentTimeMillis() + cleanupRetryDelayMs
                cleanupRetryDelayMs = math.min(cleanupRetryDelayMs * 2, CLEANUP_RETRY_MAX_MS)
            end
            push()
        end
    end
    if M.state.phase == "COUNTDOWN" then
        if not startReadyReported and isRacingParticipant() then
            local ok, result = runner.placeForRound(M.state)
            if ok then
                startReadyReported = true
                beamjoy_communications.send("avalancheStartReady", M.state.sessionId, M.state.round)
                if M.state.runtimeErrorCode == "spawn_failed" then
                    M.state.runtimeErrorCode = nil
                    push()
                end
            elseif result and result.code ~= "vehicle_unavailable" and result.code ~= "track_unavailable"
                and M.state.runtimeErrorCode ~= result.code then
                M.state.runtimeErrorCode = result.code
                push()
            end
        end
        return
    end
    if M.state.phase == "RESULTS" then
        returnAfterResults()
        return
    end
    if M.state.phase ~= "ACTIVE" or finishReported or not isRacingParticipant() then return end
    if runner.crossedFinish() then
        finishReported = true
        local elapsed = roundStartedAtMs and math.max(0, GetCurrentTimeMillis() - roundStartedAtMs) or 0
        beamjoy_communications.send("avalancheFinish", M.state.sessionId, M.state.round, elapsed)
    end
end

function M.onBJRequestRestrictions(restrictions)
    if not isRacingParticipant() then return end
    restrictions:addAll({
        "nodegrabberAction", "nodegrabberGrab", "nodegrabberRender",
        "nodegrabberStrength", "nodegrabberPadGrab", "nodegrabberPadMode",
        "recover_vehicle", "recover_vehicle_alt", "recover_to_last_road",
        "reset_physics", "reset_all_physics", "reload_vehicle",
        "switch_next_vehicle", "switch_previous_vehicle", "toggleWalkingMode",
        "dropPlayerAtCamera", "dropPlayerAtCameraNoReset",
        "toggle_slow_motion", "slower_motion", "faster_motion", "pause",
    }, true)
end

function M.onBJRequestCurrentVehicleReset(req)
    if isRacingParticipant() then req.state = false end
end

function M.onBJRequestCanSpawnVehicle(req, model, config)
    if not isRacingParticipant() or runner.isSpawningProp(model, config) then return end
    req.state = false
end
local function onInit()
    beamjoy_communications.addHandler("avalancheState", onState)
    beamjoy_communications.addHandler("avalancheLobbies", function(payload)
        if type(payload) ~= "table" then return end
        lobbyList = type(payload.lobbies) == "table" and payload.lobbies or {}
        M.state.availableTracks, M.state.settings = payload.availableTracks, payload.settings
        push()
    end)
    beamjoy_communications.addHandler("avalancheConfig", function(config)
        beamjoy_communications_ui.send("BJAvalancheConfig", config)
    end)
    beamjoy_communications.addHandler("avalancheConfigSaved", function(ok)
        beamjoy_communications_ui.send("BJAvalancheConfigSaved", ok == true)
        if ok then beamjoy_communications.send("avalancheConfigRequest") end
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheCreate", function(id)
        beamjoy_communications.send("avalancheCreate", id)
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheJoin", function(id)
        beamjoy_communications.send("avalancheJoin", id)
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheStart", function(sessionId)
        if sessionId == M.state.sessionId then beamjoy_communications.send("avalancheStart", sessionId) end
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheSetTrack", function(sessionId, id)
        if sessionId == M.state.sessionId then beamjoy_communications.send("avalancheSetTrack", sessionId, id) end
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheConfigRequest", function()
        beamjoy_communications.send("avalancheConfigRequest")
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheConfigSave", function(config)
        beamjoy_communications.send("avalancheConfigSave", config)
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheLeave", function(sessionId)
        if sessionId == M.state.sessionId then beamjoy_communications.send("avalancheLeave", sessionId) end
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheStateRequest", function()
        beamjoy_communications.send("avalancheStateRequest")
    end)
end
function M.onAvalancheResetTrigger(data)
    if type(data) ~= "table" or data.event ~= "enter" or type(M.state) ~= "table" or not M.state.active then return end
    local vehicleId = tonumber(data.subjectID)
    if not vehicleId then return end
    local vehicle = runner.getActiveOwnedProp(M.state, vehicleId)
    if not vehicle or type(vehicle.queueLuaCommand) ~= "function" then return end
    local now
    if type(os) == "table" and type(os.clock) == "function" then
        local clockOk, value = pcall(os.clock)
        if clockOk and type(value) == "number" then now = value end
    end
    if not now then return end
    if resetDebounce[vehicleId] and now - resetDebounce[vehicleId] < 2 then return end
    local queued, result = pcall(vehicle.queueLuaCommand, vehicle, "recovery.loadHome()")
    if queued and result ~= false and now then resetDebounce[vehicleId] = now end
end
_G.onAvalancheResetTrigger = M.onAvalancheResetTrigger
function M.onWorldReadyState(state)
    if state == 2 then beamjoy_communications.send("avalancheStateRequest") end
end
function M.onClientEndMission()
    runner.stop()
    completedTrackSessionId = nil
    lobbyList = {}
    resetDebounce = {}
    lastSessionId = nil
    currentRound, roundStartedAtMs, finishReported = nil, nil, nil
    M.state = { active = false }
    M.state.runtimeRoute = nil
    propAckKey, propAckValue, startReadyReported = nil, nil, nil
    returnReadyReportedAtMs = nil
    pendingReturnSnapshot = nil
    notifyState()
end
function M.onServerLeave()
    lastSnapshotSequence = 0
    runner.stop()
    completedTrackSessionId = nil
    lobbyList = {}
    resetDebounce = {}
    lastSessionId, currentRound, roundStartedAtMs, finishReported = nil, nil, nil, nil
    M.state = { active = false }
    M.state.runtimeRoute = nil
    propAckKey, propAckValue, startReadyReported = nil, nil, nil
    returnReadyReportedAtMs = nil
    pendingReturnSnapshot = nil
    notifyState()
end
M.onInit = onInit
return M
