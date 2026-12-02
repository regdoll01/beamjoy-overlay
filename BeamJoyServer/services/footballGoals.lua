-- All-time Football goals. This module is NOT a client goal handler. Only footballGrid's accepted
-- scorer branch may call recordAcceptedGoal, once per session + pre-reset ball epoch.
local M = { dependencies = { "dao_footballGoals", "services_players" } }
local lastRequestAt = {}
-- Never source an account ID from services_players.players: instantiatePlayer overlays saved,
-- name-keyed data (including a potentially stale beammpID) over the current auth result.
local authByName = {}
local verifiedByPlayerID = {}
-- Session snapshots retain the fresh account identity before a disconnect clears the player mapping.
-- Entries are keyed by account, never by BeamMP's temporary playerID or display name.
local matchParticipants = {}

-- The fresh BeamMP auth callback is the trust boundary. Guest nickname or staff /login does not
-- turn an auth guest into a BeamMP account. Clear even a prior pending auth for the same name.
local function onPlayerAuth(playerName, role, guest, identifiers)
    if type(playerName) ~= "string" or #playerName == 0 then return end
    authByName[playerName] = nil
    if guest ~= false or type(identifiers) ~= "table" then return end
    local id = dao_footballGoals.validID(identifiers.beammp)
    if id then authByName[playerName] = id end
    -- Returning nil is essential: do not change BeamMP's auth decision.
end

local function onPlayerConnecting(playerID)
    if type(playerID) ~= "number" then return end
    -- Player IDs can be reused. No earlier connection's identity may survive this callback.
    verifiedByPlayerID[playerID] = nil
    local name = MP.GetPlayerName(playerID)
    if type(name) ~= "string" or #name == 0 then return end
    local captured = authByName[name]
    authByName[name] = nil

    -- hookWithReturn may stop before our onPlayerAuth for staff bypass (return 2). The core
    -- services_players.pending record, if still present, is also populated DIRECTLY from that
    -- auth callback, before any saved player record can overwrite it. Its guest flag must agree.
    local corePending = services_players.pending and services_players.pending[name]
    local freshID
    if corePending then
        local coreID = corePending.guest == false and dao_footballGoals.validID(corePending.beammpID)
        if not coreID or (captured and captured ~= coreID) then return end
        freshID = coreID
    else
        -- If players.onPlayerConnecting ran first, pending was already cleared. Only our own
        -- callback capture is usable. BeamJoyServer's auth dispatcher captures it before the
        -- first authorization hook can short-circuit (including staff bypass).
        local player = services_players.players and services_players.players[name]
        if not player or player.playerID ~= playerID then return end
        freshID = captured
    end
    if freshID then verifiedByPlayerID[playerID] = { name = name, beammpID = freshID } end
end

local function authenticatedPlayer(playerID)
    if type(playerID) ~= "number" then return nil end
    local auth = verifiedByPlayerID[playerID]
    if not auth or MP.GetPlayerName(playerID) ~= auth.name then return nil end
    local player = services_players.players:find(function(p) return p.playerID == playerID end)
    if not player or player.playerName ~= auth.name or player.guest == true then return nil end
    return player, auth.beammpID
end

-- Call ONLY after footballGrid has accepted a goal, resolved scorerID to a current participant,
-- and established ownGoal ~= true. Pass session.id and the ballEpoch BEFORE incrementing it.
-- Never pass a reporter/client-supplied scorer, sequence or name.
local function recordAcceptedGoal(sessionId, ballEpoch, scorerID)
    local player, beammpID = authenticatedPlayer(scorerID)
    if not player then return false end
    return dao_footballGoals.record(sessionId, ballEpoch, beammpID, player.playerName)
end

local function captureMatchParticipant(sessionId, playerID, team)
    if type(sessionId) ~= "string" or type(team) ~= "number" then return false end
    local player, beammpID = authenticatedPlayer(playerID)
    if not player or not beammpID then return false end
    local byAccount = matchParticipants[sessionId] or {}
    matchParticipants[sessionId] = byAccount
    local entry = byAccount[beammpID]
    if not entry then
        entry = { beammpID = beammpID, name = player.playerName, team = team, departed = false }
        byAccount[beammpID] = entry
    elseif entry.team ~= team then
        -- A single account cannot collect two records or switch sides to manufacture a win.
        entry.teamConflict = true
    end
    entry.playerIDs = entry.playerIDs or {}
    entry.playerIDs[playerID] = true
    return true
end

local function recordMatchParticipantLeft(sessionId, participant)
    if type(participant) ~= "table" then return false end
    captureMatchParticipant(sessionId, participant.playerID, participant.leaderboardTeam or participant.team)
    local byAccount = matchParticipants[sessionId]
    if not byAccount then return false end
    for _, entry in pairs(byAccount) do
        if entry.playerIDs and entry.playerIDs[participant.playerID] then
            entry.departed = true
            if participant.team ~= (participant.leaderboardTeam or participant.team) then entry.teamChanged = true end
            return true
        end
    end
    return false
end

-- BeamMP disconnect hook dispatcher calls this before service hooks clear the verified ID.
local function captureDisconnect(playerID)
    for _, byAccount in pairs(matchParticipants) do
        for _, entry in pairs(byAccount) do
            if entry.playerIDs and entry.playerIDs[playerID] then
                entry.departed = true
                entry.playerIDs[playerID] = nil
            end
        end
    end
end

local function discardMatch(sessionId)
    matchParticipants[sessionId] = nil
end

-- A result exists only for a server-declared match finish. An abrupt session removal/map change
-- without endMatch deliberately leaves no ledger row: do not infer a score, draw, or loss.
local function recordFinishedMatch(session)
    if type(session) ~= "table" or type(session.id) ~= "string" or session.debugSolo or
        not session.startedAt or (session.winReason ~= "scoreLimit" and session.winReason ~= "timeUp" and
            session.winReason ~= "teamEmpty") then
        return false
    end
    session.participants:forEach(function(p)
        if p.team ~= (p.leaderboardTeam or p.team) then
            local _, id = authenticatedPlayer(p.playerID)
            local entry = id and matchParticipants[session.id] and matchParticipants[session.id][id]
            if entry then entry.teamChanged = true end
        end
        captureMatchParticipant(session.id, p.playerID, p.leaderboardTeam or p.team)
    end)
    local byAccount = matchParticipants[session.id] or {}
    matchParticipants[session.id] = nil
    local rows = {}
    for id, player in pairs(byAccount) do
        local won = not player.departed and not player.teamChanged and not player.teamConflict and
            session.winner ~= "draw" and player.team == session.winner
        rows[#rows + 1] = { beammpID = id, name = player.name,
            outcome = session.winner == "draw" and "draw" or (won and "win" or "loss") }
    end
    return dao_footballGoals.recordMatch(session.id, rows)
end

local function footballGoalsLeaderboardRequest(ctxt, page, sort)
    if not ctxt or not ctxt.sender then return end
    local now = GetCurrentTime()
    if lastRequestAt[ctxt.senderID] and now - lastRequestAt[ctxt.senderID] < 1 then return end
    lastRequestAt[ctxt.senderID] = now
    local player, beammpID = authenticatedPlayer(ctxt.senderID)
    if player then dao_footballGoals.updateName(beammpID, player.playerName) end
    local board = dao_footballGoals.board(beammpID, page, sort)
    if board then communications_tx.sendToPlayer(ctxt.senderID, "footballGoalsLeaderboard", board) end
end

local function onPlayerDisconnect(playerID)
    lastRequestAt[playerID] = nil
    verifiedByPlayerID[playerID] = nil
    local name = MP.GetPlayerName(playerID)
    if type(name) == "string" then authByName[name] = nil end
end

local function onInit()
    communications_rx.addHandler("footballGoalsLeaderboardRequest", footballGoalsLeaderboardRequest)
end

M.onInit = onInit
M.onPlayerAuth = onPlayerAuth
M.captureAuth = onPlayerAuth
M.onPlayerConnecting = onPlayerConnecting
M.onPlayerDisconnect = onPlayerDisconnect
M.recordAcceptedGoal = recordAcceptedGoal
M.recordFinishedMatch = recordFinishedMatch
M.captureMatchParticipant = captureMatchParticipant
M.recordMatchParticipantLeft = recordMatchParticipantLeft
M.captureDisconnect = captureDisconnect
M.discardMatch = discardMatch
M.footballGoalsLeaderboardRequest = footballGoalsLeaderboardRequest
return M
