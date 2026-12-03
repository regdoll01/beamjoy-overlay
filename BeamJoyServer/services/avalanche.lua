local M = { dependencies = { "services_avalancheCrew", "services_vehicles" } }

local availableTracks = {
    -- Five player starts in each Client/art track's beamjoyLayout; the sixth point is the finish.
    { id = "Bumps", maxParticipants = 5 },
    { id = "Straight Up", maxParticipants = 5 },
}
local resetWhitelist = { "rocks", "Puck", "steel_coil", "tirestacks", "ball", "blockwall", "engine_props" }
-- The model/config are confirmed by the read-only Prop catalogue and match Avalanche's upstream
-- reset whitelist. Pool size is deliberately small and independent of global MaxCars limits.
local PROP_POOL_SIZE = 4
local PROP_MODEL, PROP_CONFIG = "rocks", "rock2"
local DEFAULT_SETTINGS = { enabled = true, countdownSeconds = 5, tracks = { "Bumps", "Straight Up" } }
local settings = table.deepcopy(DEFAULT_SETTINGS)
local session

local function trackCapacity(trackId)
    for _, track in ipairs(availableTracks) do
        if track.id == trackId then return track.maxParticipants end
    end
end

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

local function validTrackId(id)
    if type(id) ~= "string" or #id < 1 or #id > 64 or id:find("..", 1, true)
        or id:find("/", 1, true) or id:find("\\", 1, true) or not id:match("^[A-Za-z0-9 _%-]+$") then
        return false
    end
    for _, track in ipairs(enabledTracks()) do
        if track.id == id then return true end
    end
    return false
end

local function participantRows()
    local rows = {}
    if not session then return rows end
    for _, participant in pairs(session.participants) do
        rows[#rows + 1] = {
            playerID = participant.playerID,
            playerName = participant.playerName,
            status = participant.status,
        }
    end
    table.sort(rows, function(a, b) return a.playerID < b.playerID end)
    return rows
end

local function snapshot(errorCode)
    local currentMap = tostring(services_core.getCurrentMap() or "")
    local out = {
        active = session ~= nil,
        sessionId = session and session.id or nil,
        phase = session and session.phase or "INACTIVE",
        trackId = session and session.trackId or nil,
        map = session and session.map or nil,
        hostID = session and session.hostID or nil,
        propOwnerID = session and (session.propOwnerID or false) or false,
        propPoolSize = PROP_POOL_SIZE,
        propsReady = session and session.propsReady == true or false,
        participants = participantRows(),
        maxParticipants = session and trackCapacity(session.trackId) or nil,
        availableTracks = enabledTracks(),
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
    communications_tx.sendToPlayer(id, "avalancheState", snapshot(errorCode))
end

local function broadcast(errorCode)
    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "avalancheState", snapshot(errorCode))
end

local function participantCount()
    local count = 0
    if session then for _ in pairs(session.participants) do count = count + 1 end end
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

local function findParticipant(playerID)
    return session and session.participants[playerID]
end

function M.findSessionByParticipant(playerID)
    if not session or playerID == nil then return nil end
    if session.participants[playerID] then return session end
    local numericID = tonumber(playerID)
    if numericID ~= nil and session.participants[numericID] then return session end
    return nil
end

local function addParticipant(ctxt)
    session.participants[ctxt.senderID] = {
        playerID = ctxt.senderID,
        playerName = tostring(ctxt.sender.playerName or ("Player " .. tostring(ctxt.senderID))),
        status = "WAITING",
    }
end

function M.avalancheStateRequest(ctxt)
    if ctxt and ctxt.senderID then sendTo(ctxt.senderID) end
end

function M.avalancheSetTrack(ctxt, trackId)
    if not ctxt or not ctxt.sender or not session or session.hostID ~= ctxt.senderID
        or session.phase ~= "LOBBY" or not validTrackId(trackId) then return end
    local capacity = trackCapacity(trackId)
    if capacity and participantCount() > capacity then return sendTo(ctxt.senderID, "lobby_full") end
    session.trackId = trackId
    broadcast()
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

local function isModeOwnedAvalancheProp(player, jbeam, vehData, vehID)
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
    local ownerID = session and tonumber(session.propOwnerID)
    if not id or ownerID == nil or tonumber(playerID) ~= ownerID
        or type(registered) ~= "table" or registered.jbeam ~= PROP_MODEL
        or tonumber(registered.vehicleID) ~= id then return end
    local baseline = session.propBaselineVIDs
    if type(baseline) == "table" then baseline[id] = nil end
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
    if session and session.phase == "LOBBY" and not candidate[session.trackId] then
        local capacity = trackCapacity(tracks[1])
        if capacity and participantCount() > capacity then
            return communications_tx.sendToPlayer(ctxt.senderID, "avalancheConfigSaved", false)
        end
    end
    local seconds = tonumber(input.countdownSeconds)
    if not seconds or seconds ~= seconds or seconds == math.huge then seconds = DEFAULT_SETTINGS.countdownSeconds end
    settings = {
        enabled = input.enabled == true,
        countdownSeconds = math.floor(math.max(3, math.min(15, seconds))),
        tracks = tracks,
    }
    dao_activity.save(services_core.getCurrentMap(), "avalancheSettings", settings)
    if session and session.phase == "LOBBY" and not validTrackId(session.trackId) then session.trackId = tracks[1] end
    broadcast()
    communications_tx.sendToPlayer(ctxt.senderID, "avalancheConfigSaved", true)
end

function M.avalancheCreate(ctxt, trackId)
    if not ctxt or not ctxt.sender then return end
    if session then return sendTo(ctxt.senderID, "lobby_exists") end
    if not settings.enabled then return sendTo(ctxt.senderID, "mode_disabled") end
    if not validTrackId(trackId) then return sendTo(ctxt.senderID, "invalid_track_id") end
    local map = tostring(services_core.getCurrentMap() or "")
    if map == "" then return sendTo(ctxt.senderID, "map_unavailable") end
    session = {
        id = UUID(),
        hostID = ctxt.senderID,
        propOwnerID = ctxt.senderID,
        trackId = trackId,
        map = map,
        phase = "LOBBY",
        createdAt = ctxt.time,
        participants = {},
    }
    addParticipant(ctxt)
    local createdSession, createdID = session, session.id
    if services_avalancheCrew and type(services_avalancheCrew.joinCreatedLobby) == "function" then
        services_avalancheCrew.joinCreatedLobby(ctxt, M.avalancheJoin, createdID)
    end
    -- The helper may call the validated join handler, but must not resurrect or mutate a replaced
    -- session. Keep create's publication tied to the session that was just registered.
    if session ~= createdSession or not session or session.id ~= createdID then return end
    broadcast()
end

function M.avalancheJoin(ctxt, sessionId)
    if not ctxt or not ctxt.sender then return end
    if not session or session.id ~= sessionId or session.phase ~= "LOBBY" then
        return sendTo(ctxt.senderID, "lobby_unavailable")
    end
    if findParticipant(ctxt.senderID) then return sendTo(ctxt.senderID) end
    local capacity = trackCapacity(session.trackId)
    if capacity and participantCount() >= capacity then return sendTo(ctxt.senderID, "lobby_full") end
    local map = tostring(services_core.getCurrentMap() or "")
    if map ~= session.map then return sendTo(ctxt.senderID, "wrong_map") end
    addParticipant(ctxt)
    broadcast()
end

function M.avalancheStart(ctxt)
    if not ctxt or not ctxt.sender then return end
    if not session or not findParticipant(ctxt.senderID) then return sendTo(ctxt.senderID, "not_in_lobby") end
    if session.hostID ~= ctxt.senderID then return sendTo(ctxt.senderID, "host_only") end
    if session.phase ~= "LOBBY" and session.phase ~= "RESULTS" then return sendTo(ctxt.senderID, "round_in_progress") end
    local capacity = trackCapacity(session.trackId)
    if capacity and participantCount() > capacity then return sendTo(ctxt.senderID, "lobby_full") end
    if tostring(services_core.getCurrentMap() or "") ~= session.map then return sendTo(ctxt.senderID, "wrong_map") end
    session.propOwnerID = session.hostID
    local owner = services_players.players:find(function(p) return p.playerID == session.propOwnerID end)
    session.propBaselineVIDs = snapshotPropBaseline(owner)
    session.propBaselineReady = session.propBaselineVIDs ~= nil
    session.phase = "COUNTDOWN"
    session.round = (session.round or 0) + 1
    session.propsReady = false
    session.winner, session.winnerTimeMs = nil, nil
    session.countdownEndsAt = os.time() + settings.countdownSeconds
    for _, participant in pairs(session.participants) do participant.status = "RACING" end
    local sessionId, round = session.id, session.round
    broadcast()
    utils_async.delayTask(function()
        if session and session.id == sessionId and session.round == round and session.phase == "COUNTDOWN" then
            if not session.propsReady then
                session.phase = "LOBBY"
                session.countdownEndsAt = nil
                for _, participant in pairs(session.participants) do participant.status = "WAITING" end
                broadcast("props_not_ready")
                return
            end
            session.phase = "ACTIVE"
            session.startedAt = os.time()
            session.countdownEndsAt = nil
            broadcast()
        end
    end, settings.countdownSeconds, "avalanche-countdown-" .. sessionId)
end

function M.avalanchePropsReady(ctxt, sessionId, round, ready)
    if type(ready) ~= "boolean" then return end
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId
        or (session.phase ~= "COUNTDOWN" and not (ready == false and session.phase == "ACTIVE"))
        or tonumber(round) ~= tonumber(session.round)
        or ctxt.senderID ~= session.propOwnerID then return end
    if ready ~= true then
        session.propsReady = false
        session.propsFailed = true
        session.phase = "LOBBY"
        session.countdownEndsAt = nil
        for _, participant in pairs(session.participants) do participant.status = "WAITING" end
        broadcast("props_not_ready")
        return
    end
    session.propsReady = true
    session.propsFailed = nil
    broadcast()
end

function M.avalancheFinish(ctxt, sessionId, elapsedMs)
    if not ctxt or not ctxt.sender or not session or session.id ~= sessionId or session.phase ~= "ACTIVE" then return end
    local participant = findParticipant(ctxt.senderID)
    if not participant or participant.status ~= "RACING" then return end
    elapsedMs = tonumber(elapsedMs)
    if not elapsedMs or elapsedMs < 0 or elapsedMs > 3600000 then return end
    participant.status = "FINISHED"
    session.winner = { playerID = participant.playerID, playerName = participant.playerName }
    session.winnerTimeMs = math.floor(elapsedMs)
    session.phase = "RESULTS"
    broadcast()
end

local function removeParticipant(playerID)
    if not session or not findParticipant(playerID) then return false end
    local wasHost = session.hostID == playerID
    session.participants[playerID] = nil
    if participantCount() == 0 then
        session = nil
    elseif wasHost then
        local ids = {}
        for id in pairs(session.participants) do ids[#ids + 1] = id end
        table.sort(ids)
        session.hostID = ids[1]
        session.propOwnerID = nil
        session.propBaselineVIDs = nil
        session.propBaselineReady = false
        session.propsReady = false
        session.propsFailed = nil
        if session.phase == "COUNTDOWN" or session.phase == "ACTIVE" then
            -- The previous host owns the synchronized prop pool. Reset the round so the new
            -- host can take ownership and rebuild it instead of leaving an ownerless ACTIVE race.
            session.phase = "LOBBY"
            session.countdownEndsAt = nil
            session.startedAt = nil
            session.winner, session.winnerTimeMs = nil, nil
            for _, participant in pairs(session.participants) do participant.status = "WAITING" end
        end
    end
    return true
end

function M.avalancheLeave(ctxt)
    if not ctxt or not ctxt.sender then return end
    if removeParticipant(ctxt.senderID) then broadcast() end
end

function M.onPlayerJoin(playerID)
    if type(playerID) == "number" then sendTo(playerID) end
end

function M.onPlayerDisconnect(playerID)
    if removeParticipant(playerID) then broadcast() end
end

function M.onMapChanged()
    session = nil
    loadSettings()
    broadcast()
end

function M.onInit()
    if services_vehicles and type(services_vehicles.addModeOwnedSpawnPredicate) == "function" then
        services_vehicles.addModeOwnedSpawnPredicate(isModeOwnedAvalancheProp)
    end
    communications_rx.addHandler("avalancheCreate", M.avalancheCreate)
    communications_rx.addHandler("avalancheJoin", M.avalancheJoin)
    communications_rx.addHandler("avalancheStart", M.avalancheStart)
    communications_rx.addHandler("avalancheFinish", M.avalancheFinish)
    communications_rx.addHandler("avalancheLeave", M.avalancheLeave)
    communications_rx.addHandler("avalancheStateRequest", M.avalancheStateRequest)
    communications_rx.addHandler("avalancheSetTrack", M.avalancheSetTrack)
    communications_rx.addHandler("avalancheConfigRequest", M.avalancheConfigRequest)
    communications_rx.addHandler("avalancheConfigSave", M.avalancheConfigSave)
    communications_rx.addHandler("avalanchePropsReady", M.avalanchePropsReady)
    loadSettings()
end

return M
