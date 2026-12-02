-- Persistent Escort leaderboard. Identities come only from the current BeamMP auth callback.
local M = { dependencies = { "dao_escortLeaderboard", "services_players" } }
local authByName, verifiedByPlayerID, matchParticipants, lastRequestAt = {}, {}, {}, {}

local function captureAuth(playerName, role, guest, identifiers)
    if type(playerName) ~= "string" or #playerName == 0 then return end
    authByName[playerName] = nil
    if guest ~= false or type(identifiers) ~= "table" then return end
    local id = dao_escortLeaderboard.validID(identifiers.beammp)
    if id then authByName[playerName] = id end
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
        local pendingID = pending.guest == false and dao_escortLeaderboard.validID(pending.beammpID)
        if not pendingID or (captured and captured ~= pendingID) then return end
        id = pendingID
    else
        local player = services_players.players and services_players.players[name]
        if player and (player.playerID ~= playerID or player.guest == true) then return end
        -- `onPlayerAuth` was captured before auth hooks may short-circuit for a staff bypass.
        -- If core hasn't materialized a player record yet, this fresh identity + current
        -- connection/name pair is still authoritative; never fall back to saved identity data.
        id = captured
    end
    if id then verifiedByPlayerID[playerID] = { name = name, beammpID = id } end
end

local function authenticatedPlayer(playerID)
    local auth = verifiedByPlayerID[playerID]
    if not auth or MP.GetPlayerName(playerID) ~= auth.name then return nil end
    local player = services_players.players:find(function(p) return p.playerID == playerID end)
    if player and (player.playerName ~= auth.name or player.guest == true) then return nil end
    player = player or { playerName = auth.name }
    return player, auth.beammpID
end

local function captureMatchParticipant(sessionId, participant)
    if type(sessionId) ~= "string" or type(participant) ~= "table" or
        (participant.team ~= "delivery" and participant.team ~= "interception") then return false end
    local player, id = authenticatedPlayer(participant.playerID)
    if not player or not id then return false end
    local byAccount = matchParticipants[sessionId] or {}
    matchParticipants[sessionId] = byAccount
    local entry = byAccount[id]
    if not entry then
        entry = { beammpID = id, name = player.playerName, team = participant.team, playerIDs = {}, active = {} }
        byAccount[id] = entry
    elseif entry.team ~= participant.team then
        entry.teamConflict = true
    end
    entry.playerIDs[participant.playerID] = true
    entry.active[participant.playerID] = true
    return true
end

local function markLeft(sessionId, participant)
    if type(participant) ~= "table" then return false end
    captureMatchParticipant(sessionId, participant)
    local byAccount = matchParticipants[sessionId]
    local _, id = authenticatedPlayer(participant.playerID)
    local entry = id and byAccount and byAccount[id]
    if not entry then
        for _, candidate in pairs(byAccount or {}) do
            if candidate.playerIDs[participant.playerID] then entry = candidate; break end
        end
    end
    if not entry then return false end
    entry.active[participant.playerID] = nil
    -- A same-account reconnect/rejoin must not undo the first post-start departure.
    entry.departed = true
    return true
end

-- Dispatcher calls before services_players or this service clears the auth mapping.
local function captureDisconnect(playerID)
    for _, byAccount in pairs(matchParticipants) do
        for _, entry in pairs(byAccount) do
            if entry.playerIDs[playerID] then
                entry.active[playerID] = nil
                entry.departed = true
            end
        end
    end
end

local NORMAL_REASONS = {
    cargoSurvived = true, cargoDestroyed = true, speedTimeout = true, cargoLeft = true,
    delivered = true, deliveredOvertime = true,
    deliveryWipedOut = true, interceptionWipedOut = true,
}

local function recordFinishedMatch(session)
    if type(session) ~= "table" or type(session.id) ~= "string" or session.debugSolo or
        not session.startedAt or session.state ~= "FINISHED" or not NORMAL_REASONS[session.winReason] or
        (session.winner ~= "delivery" and session.winner ~= "interception" and session.winner ~= "draw") then return false end
    local byAccount = matchParticipants[session.id] or {}
    matchParticipants[session.id] = nil
    local rows = {}
    for id, entry in pairs(byAccount) do
        local outcome
        if session.winner == "draw" then
            outcome = "draw"
        else
            local won = not entry.departed and not entry.teamConflict and entry.team == session.winner
            outcome = won and "win" or "loss"
        end
        rows[#rows + 1] = { beammpID = id, name = entry.name, outcome = outcome }
    end
    return dao_escortLeaderboard.recordMatch(session.id, rows)
end

local function discardMatch(sessionId) matchParticipants[sessionId] = nil end

local function leaderboardRequest(ctxt, page, sort)
    if not ctxt or not ctxt.sender then return end
    local now = GetCurrentTime()
    if lastRequestAt[ctxt.senderID] and now - lastRequestAt[ctxt.senderID] < 1 then return end
    lastRequestAt[ctxt.senderID] = now
    local player, id = authenticatedPlayer(ctxt.senderID)
    if player then
        dao_escortLeaderboard.updateName(id, player.playerName)
        local board = dao_escortLeaderboard.board(id, page, sort)
        if board then communications_tx.sendToPlayer(ctxt.senderID, "escortLeaderboard", board) end
    else
        local board = dao_escortLeaderboard.board(nil, page, sort)
        if board then communications_tx.sendToPlayer(ctxt.senderID, "escortLeaderboard", board) end
    end
end

local function onPlayerDisconnect(playerID)
    lastRequestAt[playerID] = nil
    verifiedByPlayerID[playerID] = nil
    local name = MP.GetPlayerName(playerID)
    if type(name) == "string" then authByName[name] = nil end
end

local function onInit() communications_rx.addHandler("escortLeaderboardRequest", leaderboardRequest) end
M.captureAuth, M.onPlayerConnecting, M.onPlayerDisconnect = captureAuth, onPlayerConnecting, onPlayerDisconnect
M.captureDisconnect, M.captureMatchParticipant = captureDisconnect, captureMatchParticipant
M.recordParticipantLeft, M.recordFinishedMatch, M.discardMatch = markLeft, recordFinishedMatch, discardMatch
M.leaderboardRequest, M.onInit = leaderboardRequest, onInit
return M
