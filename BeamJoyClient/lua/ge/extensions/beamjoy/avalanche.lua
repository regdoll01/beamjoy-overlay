local M = { state = { active = false } }
local runner = require("ge/extensions/beamjoy/avalancheRunner")
local resetDebounce = {}
local lastSessionId
local currentRound
local roundStartedAtMs
local finishReported
local propAckKey, propAckValue
local startReadyReported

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
local function onState(state)
    M.state = type(state) == "table" and state or { active = false }
    -- Runtime route is derived locally; never trust a wire/UI-provided snapshot.
    M.state.runtimeRoute = nil
    local mapOk, clientMap = pcall(function() return getCurrentLevelIdentifier and getCurrentLevelIdentifier() end)
    M.state.clientMap = mapOk and type(clientMap) == "string" and clientMap or nil
    local sessionChanged = M.state.sessionId ~= lastSessionId
    if sessionChanged or not M.state.active then resetDebounce = {} end
    lastSessionId = M.state.sessionId
    if sessionChanged or M.state.round ~= currentRound then
        currentRound = M.state.round
        roundStartedAtMs, finishReported, startReadyReported = nil, false, false
    end
    if M.state.phase == "ACTIVE" and not roundStartedAtMs then
        roundStartedAtMs = GetCurrentTimeMillis()
    end
    M.state.runtimeErrorCode = nil
    local ok, result = runner.apply(M.state)
    if not ok then
        resetDebounce = {}
        M.state.runtimeErrorCode = result and result.code or "track_load_failed"
    end
    if ok then updatePropsAndReport(true) end
    M.state.runtimeRoute = ok and runner.getRouteSnapshot() or nil
    notifyState()
end

function M.onUpdate()
    if M.state.phase == "COUNTDOWN" or M.state.phase == "ACTIVE" or M.state.phase == "RESULTS" then
        updatePropsAndReport()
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
        "recover_vehicle", "recover_vehicle_alt", "recover_to_last_road",
        "reset_physics", "reset_all_physics", "reload_vehicle",
        "switch_next_vehicle", "switch_previous_vehicle", "toggleWalkingMode",
        "dropPlayerAtCamera", "dropPlayerAtCameraNoReset",
    }, true)
end

function M.onBJRequestCurrentVehicleReset(req)
    if isRacingParticipant() then req.state = false end
end
local function onInit()
    beamjoy_communications.addHandler("avalancheState", onState)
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
    beamjoy_communications_ui.addHandler("BJAvalancheStart", function()
        beamjoy_communications.send("avalancheStart")
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheSetTrack", function(id)
        beamjoy_communications.send("avalancheSetTrack", id)
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheConfigRequest", function()
        beamjoy_communications.send("avalancheConfigRequest")
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheConfigSave", function(config)
        beamjoy_communications.send("avalancheConfigSave", config)
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheLeave", function()
        beamjoy_communications.send("avalancheLeave")
    end)
    beamjoy_communications_ui.addHandler("BJAvalancheStateRequest", function()
        beamjoy_communications.send("avalancheStateRequest")
    end)
end
function M.onAvalancheResetTrigger(data)
    if type(data) ~= "table" or data.event ~= "enter" or type(M.state) ~= "table" or not M.state.active then return end
    local vehicleId = tonumber(data.subjectID)
    if not vehicleId then return end
    local allowedJBeam = {}
    for _, name in ipairs(M.state.resetWhitelist or {}) do allowedJBeam[name] = true end
    local ownOk, ownVehicles = pcall(function() return getOwnMap() end)
    if not ownOk or type(ownVehicles) ~= "table" or not ownVehicles[vehicleId] then return end
    local now
    if type(os) == "table" and type(os.clock) == "function" then
        local clockOk, value = pcall(os.clock)
        if clockOk and type(value) == "number" then now = value end
    end
    if not now then return end
    if resetDebounce[vehicleId] and now - resetDebounce[vehicleId] < 2 then return end
    local got, vehicle = pcall(function() return be:getObjectByID(vehicleId) end)
    if not got or not vehicle or type(vehicle.queueLuaCommand) ~= "function" then return end
    local vehicleInfo = ownVehicles[vehicleId]
    local jbeam = type(vehicleInfo) == "table" and vehicleInfo.jbeam or nil
    if type(jbeam) ~= "string" or not allowedJBeam[jbeam] then return end
    local queued, result = pcall(vehicle.queueLuaCommand, vehicle, "recovery.loadHome()")
    if queued and result ~= false and now then resetDebounce[vehicleId] = now end
end
_G.onAvalancheResetTrigger = M.onAvalancheResetTrigger
function M.onWorldReadyState(state)
    if state == 2 then beamjoy_communications.send("avalancheStateRequest") end
end
function M.onClientEndMission()
    runner.stop()
    resetDebounce = {}
    lastSessionId = nil
    currentRound, roundStartedAtMs, finishReported = nil, nil, nil
    M.state = { active = false }
    M.state.runtimeRoute = nil
    propAckKey, propAckValue, startReadyReported = nil, nil, nil
    notifyState()
end
function M.onServerLeave()
    runner.stop()
    resetDebounce = {}
    lastSessionId, currentRound, roundStartedAtMs, finishReported = nil, nil, nil, nil
    M.state = { active = false }
    M.state.runtimeRoute = nil
    propAckKey, propAckValue, startReadyReported = nil, nil, nil
    notifyState()
end
M.onInit = onInit
return M
