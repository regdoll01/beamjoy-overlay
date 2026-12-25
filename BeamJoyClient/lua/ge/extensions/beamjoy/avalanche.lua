local M = { state = { active = false }, dependencies = { "beamjoy_avalancheRunner" } }
local runner = require("ge/extensions/beamjoy/avalancheRunner")

function M.isOwnedProp(vid, model)
    return runner.isOwnedProp(vid, model)
end

-- VE commands return through this module so the ACK reaches the same require()-loaded
-- Runner instance that owns apply/updateProps state, even when the extension loader
-- has also created a separate beamjoy_avalancheRunner extension instance.
function M.onPropReleaseAck(vehicleId, token, round, epoch, cycle)
    return runner.onPropReleaseAck(vehicleId, token, round, epoch, cycle)
end
function M.onPropCycleResetAck(vehicleId, token, round, epoch, cycle)
    return runner.onPropCycleResetAck(vehicleId, token, round, epoch, cycle)
end
function M.onParticipantHoldAck(vehicleId, token, round, epoch, sessionId)
    return runner.onParticipantHoldAck(vehicleId, token, round, epoch, sessionId)
end
local resetDebounce = {}
local lastSessionId
local currentRound
local roundStartedAtMs
local finishReported
local finishElapsedMs, finishRetryAtMs
local propAckKey, propAckValue
local propReadyRetryAtMs
local releaseAckKey
local propPendingAckSignature
local propPendingLogAtMs = {}
local startReadyReported
local startReadyRetryAtMs
local returnReadyReportedAtMs
local cleanupReadyReportedAtMs
local returnDeadlineAtMs
local RETURN_WAIT_TIMEOUT_MS = 25000
local cleanupRetryAtMs, cleanupRetryDelayMs = 0, 250
local CLEANUP_RETRY_MAX_MS = 5000
local loadRequested
local returnError, trackError, roundError
local lobbyList = {}
local slotStatus = {}
local lastSnapshotSequence = 0
local lastSnapshotAtMs
local lastStateRequestAtMs
local STATE_WATCHDOG_INTERVAL_MS = 5000
local pendingLeaveSessionId, pendingLeaveGeneration, pendingLeaveRetryAtMs
local EVENT_RETRY_INTERVAL_MS = 1000
local PROGRESS_SEND_INTERVAL_MS = 350
local PROGRESS_MIN_DELTA = 0.005
local PROGRESS_MIN_DISTANCE_DELTA = 0.5
local lastProgressSentAtMs, lastSentProgress, lastSentDistance

local function requestStateIfStale(now)
    local state = M.state
    local leavePending = type(state) == "table" and pendingLeaveSessionId ~= nil
        and state.sessionId == pendingLeaveSessionId and state.phase == "LOBBY"
    if type(state) ~= "table" or state.active ~= true
        or (state.phase ~= "PREPARING" and state.phase ~= "COUNTDOWN" and state.phase ~= "ACTIVE" and state.phase ~= "RESULTS"
            and not (leavePending and state.phase == "LOBBY"))
        or type(state.sessionId) ~= "string" or state.sessionId == "" then
        lastSnapshotAtMs, lastStateRequestAtMs = nil, nil
        return
    end
    if not lastSnapshotAtMs then lastSnapshotAtMs = now end
    if now - lastSnapshotAtMs < STATE_WATCHDOG_INTERVAL_MS then return end
    if lastStateRequestAtMs and now - lastStateRequestAtMs < STATE_WATCHDOG_INTERVAL_MS then return end
    lastStateRequestAtMs = now
    beamjoy_communications.send("avalancheStateRequest")
end

local function getSelfParticipant(state)
    local ok, selfName = pcall(function() return MPConfig.getNickname() end)
    if not ok or type(selfName) ~= "string" then return nil end
    for _, participant in ipairs((state and state.participants) or {}) do
        if participant.playerName == selfName then return participant end
    end
end
local function isPendingLeave(state)
    if pendingLeaveSessionId == nil or state.sessionId ~= pendingLeaveSessionId then return false end
    local self = getSelfParticipant(state)
    return self ~= nil and tonumber(self.membershipGeneration) == pendingLeaveGeneration
end

local function isRacingParticipant()
    if not M.state or (M.state.phase ~= "PREPARING" and M.state.phase ~= "COUNTDOWN"
        and M.state.phase ~= "ACTIVE") then return false end
    local participant = getSelfParticipant(M.state)
    return participant ~= nil and participant.status == "RACING"
end
local function isExcludedReturnPending()
    if not M.state or M.state.phase ~= "ACTIVE" then return false end
    local participant = getSelfParticipant(M.state)
    return participant ~= nil and participant.status == "WAITING" and runner.hasPendingReturn(M.state)
end
local function controlsRestricted()
    return isRacingParticipant() or isExcludedReturnPending()
end
local function push()
    M.state.lobbies = lobbyList
    if slotStatus.maxSlots ~= nil then
        M.state.occupiedSlots = slotStatus.occupiedSlots
        M.state.maxSlots = slotStatus.maxSlots
        M.state.drainingSlots = slotStatus.drainingSlots
        M.state.canCreate = slotStatus.canCreate
    end
    beamjoy_communications_ui.send("BJAvalancheState", M.state)
end
local function notifyState()
    push()
    if extensions and type(extensions.hook) == "function" then
        pcall(extensions.hook, "onBJAvalancheState", M.state)
    end
end
local function updatePropsAndReport()
    local state = M.state
    -- A previous session may still own an object while its teardown is retrying.
    -- Never interpret that missing current-session track as a prop readiness failure.
    if not runner.isTrackReady(state) then return end
    local ok, result = runner.updateProps(state)
    local self = getSelfParticipant(state)
    local owner = false
    for _, item in ipairs(type(state.poolPlan) == "table" and state.poolPlan or {}) do
        if tonumber(item.ownerID) == tonumber(self and self.playerID) then owner = true; break end
    end
    if not state.poolPlan or #state.poolPlan == 0 then
        owner = self and tonumber(state.propOwnerID) ~= nil
            and tonumber(state.propOwnerID) == tonumber(self.playerID) or false
    end
    if owner and (state.phase == "PREPARING" or state.phase == "COUNTDOWN" or state.phase == "ACTIVE") then
        local key = tostring(state.sessionId) .. ":" .. tostring(state.round)
            .. ":" .. tostring(state.poolGeneration or 0)
        local now = type(GetCurrentTimeMillis) == "function" and GetCurrentTimeMillis() or nil
        local acknowledged = type(state.poolPlan) == "table"
        for _, item in ipairs(type(state.poolPlan) == "table" and state.poolPlan or {}) do
            if tonumber(item.ownerID) == tonumber(self and self.playerID)
                and item.status ~= "HELD" then acknowledged = false; break end
        end
        if (state.phase == "PREPARING" or state.phase == "COUNTDOWN")
            and ok and (propAckKey ~= key or propAckValue ~= true
                or (not acknowledged and now and now >= (propReadyRetryAtMs or 0))) then
            propAckKey, propAckValue = key, true
            propReadyRetryAtMs = now and now + EVENT_RETRY_INTERVAL_MS or nil
            propPendingAckSignature, propPendingLogAtMs = nil, {}
            beamjoy_communications.send("avalanchePropsReady", state.sessionId, state.round, true, nil,
                state.epoch, state.poolGeneration)
        elseif not ok and result and result.code == "prop_sync_pending" then
            local context = type(result.context) == "table" and result.context or {}
            local signature = table.concat({ key, tostring(context.reason or "unknown"),
                tostring(context.stage or ""), tostring(context.cycle or ""),
                tostring(context.vid or ""), tostring(context.index or context.slot or "") }, ":")
            local transientPad = context.reason == "prop_pad_unstable"
                or context.reason == "prop_pad_control_pending"
            local slotKey = tostring(state.sessionId) .. "|"
                .. tostring(context.index or context.slot or context.vid or "unknown")
            local lastLoggedAt = propPendingLogAtMs[slotKey]
            local reportPending = transientPad and (lastLoggedAt == nil
                or now and now - lastLoggedAt >= 2000)
                or not transientPad and propPendingAckSignature ~= signature
            if reportPending then
                propPendingAckSignature = signature
                if transientPad then propPendingLogAtMs[slotKey] = now or 0 end
                if type(log) == "function" then
                    local pos = type(context.pos) == "table" and context.pos or {}
                    local function finite(v)
                        return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
                    end
                    local position = finite(pos.x) and finite(pos.y) and finite(pos.z)
                        and string.format("%.3f,%.3f,%.3f", pos.x, pos.y, pos.z) or "unknown"
                    pcall(log, "I", "BeamJoy Avalanche", string.format(
                        "prop preparation pending code=%s session=%s round=%s track=%s reason=%s stage=%s cycle=%s vid=%s resetAck=%s pos=%s surfaceZ=%s z=%s speed=%s delta=%s",
                        tostring(result.code), tostring(state.sessionId), tostring(state.round),
                        tostring(state.trackId), tostring(context.reason or "unknown"),
                        tostring(context.stage or "unknown"), tostring(context.cycle or "unknown"),
                        tostring(context.vid or "unknown"), tostring(context.resetAck), position,
                        tostring(context.surfaceZ or "unknown"), tostring(context.z or "unknown"),
                        tostring(context.speed or "unknown"), tostring(context.delta or "unknown")))
                end
                beamjoy_communications.send("avalanchePropsReady", state.sessionId, state.round, "pending",
                    { state = "pending", code = result.code, context = context }, state.epoch,
                    state.poolGeneration)
            end
        elseif not ok and result and result.code ~= "prop_sync_pending" and
            (propAckKey ~= key or propAckValue ~= false) then
            propAckKey, propAckValue = key, false
            propPendingAckSignature, propPendingLogAtMs = nil, {}
            local context = type(result.context) == "table" and result.context or {}
            local fields = {}
            for _, name in ipairs({ "reason", "stage", "cycle", "vid", "resetAck", "pos", "surfaceZ", "z", "speed", "delta",
                "index", "model", "config", "expected", "actual",
                "declared", "poolSize", "propPoolSize", "planCount", "poolPlanSummary", "participantIDs",
                "enabledModelConfigs",
                "phase", "progress", "lateral", "x", "y", "minZ", "maxZ",
                "trackLength", "lateralLimit", "sampleCount", "valueType", "value", "beforeVID", "currentVID",
                "error", "detail" }) do
                local value = context[name]
                if name == "pos" and type(value) == "table" then
                    local function finite(v)
                        return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
                    end
                    value = finite(value.x) and finite(value.y) and finite(value.z)
                        and string.format("%.3f,%.3f,%.3f", value.x, value.y, value.z) or nil
                end
                if value ~= nil then
                    local limit = name == "poolPlanSummary" and 2400 or 160
                    local rendered = tostring(value):gsub("[%c]", " "):sub(1, limit)
                    fields[#fields + 1] = name .. "=" .. rendered
                end
            end
            local detail = #fields > 0 and (" " .. table.concat(fields, " ")) or ""
            if type(log) == "function" then
                pcall(log, "E", "BeamJoy Avalanche", string.format(
                    "prop preparation failed stage=send_negative_readiness_ack code=%s session=%s round=%s epoch=%s track=%s%s",
                    tostring(result.code), tostring(state.sessionId), tostring(state.round),
                    tostring(state.epoch), tostring(state.trackId), detail))
            end
            beamjoy_communications.send("avalanchePropsReady", state.sessionId, state.round, false,
                { code = result.code, context = context }, state.epoch, state.poolGeneration)
        end
        if state.phase == "ACTIVE" and ok and runner.isPoolReleased(state) and releaseAckKey ~= key then
            releaseAckKey = key
            beamjoy_communications.send("avalanchePropsReady", state.sessionId, state.round, true,
                { stage = "release_command_applied", epoch = state.epoch }, state.epoch,
                state.poolGeneration)
        end
    else
        propAckKey, propAckValue, propPendingAckSignature, propReadyRetryAtMs = nil, nil, nil, nil
        propPendingLogAtMs = {}
    end
    if not ok and result and result.code ~= "prop_sync_pending" and result.code ~= "track_unavailable" then
        roundError = result.code
    end
end
local function cleanupTrack(now)
    if now < cleanupRetryAtMs then return false end
    if runner.stop() then
        cleanupRetryAtMs, cleanupRetryDelayMs = 0, 250
        return true
    end
    cleanupRetryAtMs = now + cleanupRetryDelayMs
    cleanupRetryDelayMs = math.min(cleanupRetryDelayMs * 2, CLEANUP_RETRY_MAX_MS)
    return false
end

local function advanceLifecycle()
    local state = M.state
    local now = type(GetCurrentTimeMillis) == "function" and GetCurrentTimeMillis() or 0
    if state.phase == "ACTIVE" then runner.releaseParticipantHold(state) end
    local needsCleanup = runner.needsCleanup(state)
    local participant = getSelfParticipant(state)
    local excludedPlacement = state.phase == "ACTIVE" and participant ~= nil
        and participant.status == "WAITING" and runner.hasPendingReturn(state)
    -- Only the placement that owns the old geometry can delay its removal.
    local results = state.phase == "RESULTS"
    if excludedPlacement then
        -- A placed racer whose StartReady never reached the server is excluded
        -- at the countdown boundary. Restore their car but keep the shared race
        -- geometry and props alive for the participants who did start.
        local hadPendingReturn = runner.hasPendingReturn(state)
        local returned, result = runner.returnToSavedPosition(state)
        returnError = not returned and result.code or nil
        if returned and hadPendingReturn and extensions and type(extensions.hook) == "function" then
            pcall(extensions.hook, "onBJScenarioChanged")
        end
    elseif needsCleanup and runner.hasPendingReturn() and not (results and runner.hasPendingReturn(state)) then
        returnDeadlineAtMs = returnDeadlineAtMs or now + RETURN_WAIT_TIMEOUT_MS
        local returned, result = runner.returnToSavedPosition()
        returnError = not returned and result.code or nil
        -- The wait can expire for a vanished car. A live car still needs its track.
        if not returned and now >= returnDeadlineAtMs and runner.isReturnVehicleGone() then
            runner.abandonReturn()
        end
    end
    if not runner.hasPendingReturn() then returnDeadlineAtMs = nil end

    -- A player never placed in this round can ACK even if an older arena is
    -- still being removed. Return and cleanup each keep their own progress.
    if results then
        local returned, result = runner.returnToSavedPosition(state)
        if not returned then
            returnError = result.code
        elseif not returnReadyReportedAtMs or now - returnReadyReportedAtMs >= 1000 then
            returnReadyReportedAtMs = now
            beamjoy_communications.send("avalancheReturnReady", state.sessionId, state.round)
        end
    end
    if not runner.hasPendingReturn() then returnError = nil end

    if needsCleanup and not runner.hasPendingReturn() then
        needsCleanup = not cleanupTrack(now)
    end
    if not needsCleanup and loadRequested then
        loadRequested = false
        local ok, result = runner.apply(state)
        trackError = not ok and result.code or nil
        if not ok and runner.needsCleanup(state) then needsCleanup = not cleanupTrack(now) end
    end
    if not needsCleanup then
        updatePropsAndReport()
        if (state.cleanupPending or state.cleanupTicket) and not runner.hasPendingReturn()
            and (not cleanupReadyReportedAtMs or now - cleanupReadyReportedAtMs >= 1000) then
            cleanupReadyReportedAtMs = now
            if state.cleanupTicket then
                beamjoy_communications.send("avalancheCleanupReady",
                    state.cleanupSessionId, state.cleanupRound, state.cleanupTicket)
            else
                beamjoy_communications.send("avalancheStateRequest")
            end
        end
    end
    local previousError, previousRoute = state.runtimeErrorCode, state.runtimeRoute
    state.runtimeErrorCode = returnError or (needsCleanup and "cleanup_failed") or trackError or roundError
    if not runner.isTrackReady(state) or needsCleanup then
        state.runtimeRoute = nil
    elseif not previousRoute then
        state.runtimeRoute = runner.getRouteSnapshot()
    end
    return previousError ~= state.runtimeErrorCode or previousRoute ~= state.runtimeRoute
end

local function onState(state)
    if type(state) ~= "table" or type(state.sequence) ~= "number"
        or state.sequence <= lastSnapshotSequence then return end
    lastSnapshotSequence = state.sequence
    lastSnapshotAtMs = type(GetCurrentTimeMillis) == "function" and GetCurrentTimeMillis() or nil
    lastStateRequestAtMs = nil
    if pendingLeaveSessionId and (state.active ~= true or state.sessionId ~= pendingLeaveSessionId
        or not isPendingLeave(state)) then
        pendingLeaveSessionId, pendingLeaveGeneration, pendingLeaveRetryAtMs = nil, nil, nil
    end
    local previousState = M.state
    local sessionChanged = state.sessionId ~= lastSessionId
    if sessionChanged or state.round ~= currentRound or not state.active then resetDebounce = {} end
    lastSessionId = state.sessionId
    if sessionChanged or state.round ~= currentRound then
        currentRound = state.round
        propAckKey, propAckValue, propPendingAckSignature, propReadyRetryAtMs = nil, nil, nil, nil
        propPendingLogAtMs = {}
        releaseAckKey = nil
        roundStartedAtMs, finishReported, startReadyReported = nil, false, false
        finishElapsedMs, finishRetryAtMs, startReadyRetryAtMs = nil, nil, nil
        returnReadyReportedAtMs, cleanupReadyReportedAtMs = nil, nil
        lastProgressSentAtMs, lastSentProgress, lastSentDistance = nil, nil, nil
    end
    if previousState.phase ~= state.phase then
        returnReadyReportedAtMs, cleanupReadyReportedAtMs = nil, nil
        lastProgressSentAtMs, lastSentProgress, lastSentDistance = nil, nil, nil
    end
    if state.phase == "ACTIVE" and not roundStartedAtMs then roundStartedAtMs = GetCurrentTimeMillis() end
    -- Route and teardown state are derived locally.
    state.cleanupTrack = state.phase == "LOBBY" and (state.round or 0) > 0
    state.runtimeRoute, state.runtimeErrorCode = nil, nil
    loadRequested = state.active == true and not state.cleanupTrack and state.phase ~= "RESULTS"
    trackError, roundError = nil, nil
    local mapOk, clientMap = pcall(function() return getCurrentLevelIdentifier and getCurrentLevelIdentifier() end)
    state.clientMap = mapOk and type(clientMap) == "string" and clientMap or nil
    M.state = state
    if extensions and type(extensions.hook) == "function" then
        pcall(extensions.hook, "onBJScenarioChanged")
    end
    advanceLifecycle()
    notifyState()
end

function M.onUpdate()
    local now = type(GetCurrentTimeMillis) == "function" and GetCurrentTimeMillis() or nil
    if now then
        if pendingLeaveSessionId and isPendingLeave(M.state) and now >= (pendingLeaveRetryAtMs or 0) then
            beamjoy_communications.send("avalancheLeave", pendingLeaveSessionId, pendingLeaveGeneration)
            pendingLeaveRetryAtMs = now + EVENT_RETRY_INTERVAL_MS
        end
        requestStateIfStale(now)
    end
    if advanceLifecycle() then push() end
    if M.state.phase == "PREPARING" or M.state.phase == "COUNTDOWN" then
        if startReadyReported and startReadyRetryAtMs and now and now >= startReadyRetryAtMs
            and isRacingParticipant() then
            beamjoy_communications.send("avalancheStartReady", M.state.sessionId, M.state.round, M.state.epoch)
            startReadyRetryAtMs = now + EVENT_RETRY_INTERVAL_MS
        elseif not startReadyReported and isRacingParticipant() then
            local replicasReady = runner.poolReplicasReady(M.state)
            local ok, result = false, { code = "prop_sync_pending" }
            if replicasReady then ok, result = runner.placeForRound(M.state) end
            if ok then
                startReadyReported = true
                beamjoy_communications.send("avalancheStartReady", M.state.sessionId, M.state.round, M.state.epoch)
                startReadyRetryAtMs = now and now + EVENT_RETRY_INTERVAL_MS or nil
                if roundError == "spawn_failed" then
                    roundError = nil
                    M.state.runtimeErrorCode = nil
                    push()
                end
            elseif replicasReady and result and result.code ~= "vehicle_unavailable" and result.code ~= "track_unavailable"
                and roundError ~= result.code then
                roundError = result.code
                M.state.runtimeErrorCode = roundError
                push()
            end
        end
        return
    end
    if M.state.phase == "ACTIVE" and finishReported and finishElapsedMs and finishRetryAtMs
        and now and now >= finishRetryAtMs and isRacingParticipant() then
        beamjoy_communications.send("avalancheFinish", M.state.sessionId, M.state.round, finishElapsedMs)
        finishRetryAtMs = now + EVENT_RETRY_INTERVAL_MS
        return
    end
    if M.state.phase ~= "ACTIVE" or finishReported or not isRacingParticipant()
        or not runner.isTrackReady(M.state) then return end
    if runner.crossedFinish() then
        finishReported = true
        finishElapsedMs = roundStartedAtMs and math.max(0, GetCurrentTimeMillis() - roundStartedAtMs) or 0
        beamjoy_communications.send("avalancheFinish", M.state.sessionId, M.state.round, finishElapsedMs)
        finishRetryAtMs = now and now + EVENT_RETRY_INTERVAL_MS or nil
        return
    end
    if now and type(runner.getProgressSnapshot) == "function"
        and (not lastProgressSentAtMs or now - lastProgressSentAtMs >= PROGRESS_SEND_INTERVAL_MS) then
        local sample = runner.getProgressSnapshot()
        if type(sample) == "table" and type(sample.progress) == "number"
            and type(sample.distanceToFinish) == "number" then
            local changed = lastSentProgress == nil
                or math.abs(sample.progress - lastSentProgress) >= PROGRESS_MIN_DELTA
                or math.abs(sample.distanceToFinish - (lastSentDistance or 0)) >= PROGRESS_MIN_DISTANCE_DELTA
            if changed then
                lastProgressSentAtMs = now
                lastSentProgress = sample.progress
                lastSentDistance = sample.distanceToFinish
                M.state.localProgress = {
                    progress = sample.progress,
                    distanceToFinish = sample.distanceToFinish,
                }
                beamjoy_communications.send("avalancheProgress", M.state.sessionId, M.state.round,
                    sample.progress, sample.distanceToFinish)
                push()
            end
        end
    end
end

function M.onBJRequestRestrictions(restrictions)
    if not controlsRestricted() then return end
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
    if controlsRestricted() then req.state = false end
end

function M.onBJRequestCanSpawnVehicle(req, model, config)
    if not controlsRestricted() or runner.isSpawningProp(model, config) then return end
    req.state = false
end
local function onInit()
    beamjoy_communications_ui.addHandler("BJAvalancheLeaderboardRequest", function(page, sort, trackId)
        beamjoy_communications.send("avalancheLeaderboardRequest", page, sort, trackId)
    end)
    beamjoy_communications.addHandler("avalancheLeaderboard", function(data)
        beamjoy_communications_ui.send("BJAvalancheLeaderboard", data or {})
    end)
    beamjoy_communications.addHandler("avalancheState", onState)
    beamjoy_communications.addHandler("avalancheLobbies", function(payload)
        if type(payload) ~= "table" then return end
        lobbyList = type(payload.lobbies) == "table" and payload.lobbies or {}
        if payload.maxSlots ~= nil then
            slotStatus = {
                occupiedSlots = payload.occupiedSlots,
                maxSlots = payload.maxSlots,
                drainingSlots = payload.drainingSlots,
                canCreate = payload.canCreate,
            }
        end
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
    beamjoy_communications_ui.addHandler("BJAvalancheCreate", function(id, opts)
        if type(opts) == "table" then
            beamjoy_communications.send("avalancheCreate", id, opts)
        else
            beamjoy_communications.send("avalancheCreate", id)
        end
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheJoin", function(id)
        beamjoy_communications.send("avalancheJoin", id)
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheStart", function(sessionId)
        if sessionId == M.state.sessionId and M.state.phase == "LOBBY" and not M.state.cleanupPending
            and not runner.needsCleanup(M.state) then
            beamjoy_communications.send("avalancheStart", sessionId)
        end
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheSetTrack", function(sessionId, id)
        if sessionId == M.state.sessionId then beamjoy_communications.send("avalancheSetTrack", sessionId, id) end
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheSetPool", function(sessionId, options)
        if sessionId == M.state.sessionId and M.state.phase == "LOBBY" then
            beamjoy_communications.send("avalancheSetPool", sessionId, options)
        end
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheConfigRequest", function()
        beamjoy_communications.send("avalancheConfigRequest")
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheConfigSave", function(config)
        beamjoy_communications.send("avalancheConfigSave", config)
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheLeave", function(sessionId)
        if sessionId == M.state.sessionId then
            local participant = getSelfParticipant(M.state)
            local generation = participant and tonumber(participant.membershipGeneration)
            if M.state.active == true and generation then
                pendingLeaveSessionId, pendingLeaveGeneration = sessionId, generation
                pendingLeaveRetryAtMs = (type(GetCurrentTimeMillis) == "function" and GetCurrentTimeMillis() or 0)
                lastSnapshotAtMs, lastStateRequestAtMs = pendingLeaveRetryAtMs, nil
            end
            beamjoy_communications.send("avalancheLeave", sessionId, generation)
            if generation then pendingLeaveRetryAtMs = (type(GetCurrentTimeMillis) == "function"
                and GetCurrentTimeMillis() or 0) + EVENT_RETRY_INTERVAL_MS end
        end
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
    local queued, result = pcall(runner.requestPropCycleReset, M.state, vehicleId)
    if queued and result == true and now then resetDebounce[vehicleId] = now end
end
_G.onAvalancheResetTrigger = M.onAvalancheResetTrigger
function M.onWorldReadyState(state)
    if state == 2 then beamjoy_communications.send("avalancheStateRequest") end
end
function M.onClientEndMission()
    runner.abandonReturn()
    lobbyList, slotStatus, resetDebounce = {}, {}, {}
    lastSessionId, currentRound, roundStartedAtMs, finishReported = nil, nil, nil, nil
    propAckKey, propAckValue, propPendingAckSignature, propReadyRetryAtMs, startReadyReported = nil, nil, nil, nil, nil
    propPendingLogAtMs = {}
    releaseAckKey = nil
    returnReadyReportedAtMs, cleanupReadyReportedAtMs, returnDeadlineAtMs = nil, nil, nil
    finishElapsedMs, finishRetryAtMs, startReadyRetryAtMs = nil, nil, nil
    loadRequested, returnError, trackError, roundError = false, nil, nil, nil
    lastSnapshotAtMs, lastStateRequestAtMs = nil, nil
    pendingLeaveSessionId, pendingLeaveGeneration, pendingLeaveRetryAtMs = nil, nil, nil
    lastProgressSentAtMs, lastSentProgress, lastSentDistance = nil, nil, nil
    M.state = { active = false }
    advanceLifecycle()
    notifyState()
end

function M.onServerLeave()
    lastSnapshotSequence = 0
    M.onClientEndMission()
end
M.onInit = onInit
return M
