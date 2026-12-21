local M = { dependencies = { "services_avalancheGrid" } }

local availableTracks = {
    -- Five player starts in each Client/art track's beamjoyLayout; the sixth point is the finish.
    { id = "Bumps", maxParticipants = 5 },
    { id = "Straight Up", maxParticipants = 5 },
}
local DEFAULT_SETTINGS = { enabled = true, countdownSeconds = 5, tracks = { "Bumps", "Straight Up" } }
local settings = table.deepcopy(DEFAULT_SETTINGS)

local function loadSettings()
    local saved = dao_activity.get(services_core.getCurrentMap(), "avalancheSettings")
    settings = table.deepcopy(DEFAULT_SETTINGS)
    if type(saved) ~= "table" then return end
    if type(saved.enabled) == "boolean" then settings.enabled = saved.enabled end
    local countdown = tonumber(saved.countdownSeconds)
    if countdown then settings.countdownSeconds = math.floor(math.max(3, math.min(15, countdown))) end
    if type(saved.tracks) == "table" then
        local chosen = {}
        for _, trackId in ipairs(saved.tracks) do
            for _, track in ipairs(availableTracks) do
                if track.id == trackId then chosen[trackId] = true end
            end
        end
        if next(chosen) then
            settings.tracks = {}
            for _, track in ipairs(availableTracks) do
                if chosen[track.id] then settings.tracks[#settings.tracks + 1] = track.id end
            end
        end
    end
end

local function enabledTracks()
    local out = {}
    for _, track in ipairs(availableTracks) do
        for _, id in ipairs(settings.tracks) do
            if id == track.id then out[#out + 1] = track; break end
        end
    end
    return out
end

function M.avalancheConfigRequest(ctxt)
    if ctxt and ctxt.senderID then
        communications_tx.sendToPlayer(ctxt.senderID, "avalancheConfig", {
            settings = settings,
            tracks = availableTracks,
            map = services_core.getCurrentMap(),
        })
    end
end

function M.avalancheConfigSave(ctxt, input)
    if not ctxt or not ctxt.sender or not services_permissions.hasAllPermissions(
        ctxt.senderID, BJ_PERMISSIONS.EditAvalancheArenas) then
        if ctxt and ctxt.senderID then
            communications_tx.sendToPlayer(ctxt.senderID, "avalancheConfigSaved", false)
        end
        return
    end
    if type(input) ~= "table" or type(input.tracks) ~= "table" then
        return communications_tx.sendToPlayer(ctxt.senderID, "avalancheConfigSaved", false)
    end
    local candidate = {}
    for _, trackId in ipairs(input.tracks) do
        if type(trackId) == "string" then
            for _, track in ipairs(availableTracks) do
                if track.id == trackId then candidate[trackId] = true end
            end
        end
    end
    local tracks = {}
    for _, track in ipairs(availableTracks) do
        if candidate[track.id] then tracks[#tracks + 1] = track.id end
    end
    if #tracks == 0 then return communications_tx.sendToPlayer(ctxt.senderID, "avalancheConfigSaved", false) end
    if not services_avalancheGrid.canApplyTracks(candidate, tracks[1]) then
        return communications_tx.sendToPlayer(ctxt.senderID, "avalancheConfigSaved", false)
    end
    local seconds = tonumber(input.countdownSeconds)
    if not seconds or seconds ~= seconds or seconds == math.huge then seconds = DEFAULT_SETTINGS.countdownSeconds end
    settings = {
        enabled = input.enabled == true,
        countdownSeconds = math.floor(math.max(3, math.min(15, seconds))),
        tracks = tracks,
    }
    dao_activity.save(services_core.getCurrentMap(), "avalancheSettings", settings)
    services_avalancheGrid.configure(settings, availableTracks, enabledTracks(), true)
    communications_tx.sendToPlayer(ctxt.senderID, "avalancheConfigSaved", true)
end

-- Keep existing integrations on the public Avalanche service.
function M.findSessionByParticipant(playerID)
    return services_avalancheGrid.findSessionByParticipant(playerID)
end

function M.onNativeVehicleDeleted(playerID, vehID, registered)
    services_avalancheGrid.onNativeVehicleDeleted(playerID, vehID, registered)
end

function M.resolvePropConfig(jbeam, vehData)
    return services_avalancheGrid.resolvePropConfig(jbeam, vehData)
end

function M.onNativeVehicleRegistered(playerID, vehID, registered, config)
    return services_avalancheGrid.onNativeVehicleRegistered(playerID, vehID, registered, config)
end

function M.onNativeVehicleRegistrationFailed(playerID, vehID)
    return services_avalancheGrid.onNativeVehicleRegistrationFailed(playerID, vehID)
end

function M.onNativeVehicleSpawnRejected(playerID, vehID, jbeam, vehData, group, currentCount)
    return services_avalancheGrid.onNativeVehicleSpawnRejected(playerID, vehID, jbeam, vehData, group, currentCount)
end

function M.onMapChanged()
    loadSettings()
    services_avalancheGrid.configure(settings, availableTracks, enabledTracks())
    services_avalancheGrid.clearForMapChange()
end

function M.onInit()
    communications_rx.addHandler("avalancheConfigRequest", M.avalancheConfigRequest)
    communications_rx.addHandler("avalancheConfigSave", M.avalancheConfigSave)
    loadSettings()
    services_avalancheGrid.configure(settings, availableTracks, enabledTracks())
end

return M
