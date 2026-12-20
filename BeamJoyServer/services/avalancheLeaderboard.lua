-- Server-authenticated Avalanche finishes. No dependency on the mutable grid.
local M = { dependencies = { "dao_avalancheLeaderboard", "services_players" } }
local MIN_FINISH_SECONDS = 5
local authByName, verifiedByPlayerID, lastRequestAt = {}, {}, {}

local function captureAuth(playerName, role, guest, identifiers)
    if type(playerName) ~= "string" or #playerName == 0 then return end
    authByName[playerName] = nil
    if guest ~= false or type(identifiers) ~= "table" then return end
    authByName[playerName] = dao_avalancheLeaderboard.validID(identifiers.beammp)
end

local function onPlayerConnecting(playerID)
    if type(playerID) ~= "number" then return end
    verifiedByPlayerID[playerID] = nil
    local name = MP.GetPlayerName(playerID)
    if type(name) ~= "string" or #name == 0 then return end
    local captured = authByName[name]
    authByName[name] = nil
    local pending = services_players.pending and services_players.pending[name]
    local id
    if pending then
        local pendingID = pending.guest == false and dao_avalancheLeaderboard.validID(pending.beammpID)
        if not pendingID or (captured and captured ~= pendingID) then return end
        id = pendingID
    else
        local player = services_players.players and services_players.players[name]
        if player and (player.playerID ~= playerID or player.guest == true) then return end
        id = captured
    end
    if id then
        for otherPlayerID, auth in pairs(verifiedByPlayerID) do
            if otherPlayerID ~= playerID and auth.beammpID == id and MP.GetPlayerName(otherPlayerID) == auth.name then
                return
            end
        end
        verifiedByPlayerID[playerID] = { name = name, beammpID = id }
    end
end

local function authenticatedPlayer(playerID)
    local auth = verifiedByPlayerID[playerID]
    if not auth or MP.GetPlayerName(playerID) ~= auth.name then return nil end
    local player = services_players.players:find(function(p) return p.playerID == playerID end)
    if player and (player.playerName ~= auth.name or player.guest == true) then return nil end
    return (player and player.playerName or auth.name), auth.beammpID
end

-- Called only after the grid has accepted the first finish and entered RESULTS.
local function recordFinishedRound(sessionId, round, trackId, difficulty, startedAt, playerID, playerName, elapsedMs, serverNow)
    if type(startedAt) ~= "number" or startedAt ~= startedAt or startedAt <= 0 or
        startedAt == math.huge or startedAt % 1 ~= 0 or type(serverNow) ~= "number" or
        serverNow ~= serverNow or serverNow == math.huge or serverNow % 1 ~= 0 or
        serverNow < startedAt or type(playerID) ~= "number" or type(elapsedMs) ~= "number" or
        elapsedMs ~= elapsedMs or elapsedMs < 0 or elapsedMs > 3600000 then return false end
    local name, id = authenticatedPlayer(playerID)
    if not id or name ~= playerName then return false end
    -- BeamJoy v2.0.1 accepts client-reported finishes like Football/Escort; the board enforces a server wall-clock floor.
    local serverElapsedMs = (serverNow - startedAt) * 1000
    if serverElapsedMs < MIN_FINISH_SECONDS * 1000 or serverElapsedMs > 3600000 then return false end
    -- Allow +/-1s for os.time() integer truncation while keeping the 5s floor and rejecting spoofed outliers.
    local minElapsedMs = math.max(MIN_FINISH_SECONDS * 1000, serverElapsedMs - 1000)
    local maxElapsedMs = math.min(3600000, serverElapsedMs + 1000)
    if elapsedMs < minElapsedMs or elapsedMs > maxElapsedMs then
        if type(LogWarn) == "function" then
            pcall(LogWarn, "Avalanche leaderboard: implausible client elapsed time for " .. tostring(sessionId))
        end
        elapsedMs = serverElapsedMs
    end
    return dao_avalancheLeaderboard.recordRound({ schemaVersion = 1, sessionId = sessionId,
        round = round, trackId = trackId, difficulty = difficulty, elapsedMs = elapsedMs,
        beammpID = id, name = name })
end

local function captureDisconnect(playerID)
    -- The accepted finish is recorded synchronously before disconnect dispatch.
    lastRequestAt[playerID] = nil
end

local function onPlayerDisconnect(playerID)
    verifiedByPlayerID[playerID], lastRequestAt[playerID] = nil, nil
    local name = MP.GetPlayerName(playerID)
    if type(name) == "string" then authByName[name] = nil end
end

local function leaderboardRequest(ctxt, page, sort, trackId)
    if not ctxt or not ctxt.sender or type(ctxt.senderID) ~= "number" then return end
    local now = GetCurrentTime()
    if lastRequestAt[ctxt.senderID] and now - lastRequestAt[ctxt.senderID] < 1 then return end
    lastRequestAt[ctxt.senderID] = now
    local name, id = authenticatedPlayer(ctxt.senderID)
    if name then dao_avalancheLeaderboard.updateName(id, name) end
    local board = dao_avalancheLeaderboard.board(id, page, sort, trackId)
    if board then communications_tx.sendToPlayer(ctxt.senderID, "avalancheLeaderboard", board) end
end

local function onInit()
    communications_rx.addHandler("avalancheLeaderboardRequest", leaderboardRequest)
end

M.captureAuth, M.captureDisconnect = captureAuth, captureDisconnect
M.onPlayerConnecting, M.onPlayerDisconnect = onPlayerConnecting, onPlayerDisconnect
M.recordFinishedRound, M.leaderboardRequest, M.onInit = recordFinishedRound, leaderboardRequest, onInit
return M
