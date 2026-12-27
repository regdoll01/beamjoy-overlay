-- === FILE: BeamJoyServer/services/footballGrid.lua ===
--- Live Football session state machine (LOBBY -> COUNTDOWN -> PLAY -> FINISHED). Split from
--- services/football.lua the same way escort.lua / escortGrid.lua are split : football.lua owns the
--- static arena definitions for the current map, this file owns everything that happens while a match
--- runs.
---
--- The server owns the roster, teams, phase, clocks, score and results. It selects the ball owner
--- and advances the epoch. The owner registers the BeamMP ball identity; clients observe contacts
--- and goal crossings. This grid validates those observations against the live session before
--- they can affect score, attribution or the leaderboard.
---
--- Each live session reserves a distinct non-overlapping physical arena.
---
--- Event contract (client -> server, registered in onInit). The sender is ALWAYS taken from
--- BJSContext (ctxt.senderID) ; a player id supplied inside a payload is never trusted.
---   footballStart(ctxt, arenaId?)                        open a LOBBY session on a selected arena
---   footballJoin(ctxt, sessionId)
---   footballLeave(ctxt, sessionId)
---   footballReady(ctxt, sessionId, ready, vehicleModel?)
---   footballCancel(ctxt, sessionId)                     starter or staff only
---   footballTouch(ctxt, sessionId, ballVID, ballKey?, ballEpoch?)   ball contact report, throttled per player
---   footballGoal(ctxt, sessionId, defendedTeam, ballVID, ballKey?, seq?, ballEpoch?)
---       defendedTeam : 1|2, the team whose goal the ball crossed (the DEFENDING side)
---       seq          : optional monotonically increasing per-session event sequence, used to drop
---                      duplicated or reordered reports
---   footballTouch / footballGoal also accept a single table instead of positional arguments
---   ({ vid = ..., key = ... } for touch, { defendedTeam = ..., vid = ..., key = ..., seq = ... }
---   for goal), so the client runner can send whichever shape it builds.
---
--- Server -> client :
---   footballSessionUpdate(payload)   full snapshot (state, teams, score, timers, arena, ball,
---                                    ballSpawnerID, ballEpoch, lastTouch, lastGoal), sent on
---                                    state/roster changes
---   footballSessionTick(payload)     compact score/timer/ball-epoch update once per second
---   footballBallReplace(payload)     sent to the ball owner when the ball epoch bumps (a goal) or
---                                    ownership is handed to it : reset/recreate its ball prop
---   footballSessionRemoved(sessionId)
---   footballSessionsList(summaries)  broadcast to everyone, for the lobby browser
---
--- Ball ownership : exactly one participant owns the live ball prop (session.ballSpawnerID), picked
--- deterministically as the smallest connected playerID. It is reassigned on leave/disconnect and
--- never changed by a goal, so the epoch bump and the replace event always target the same client.

---@alias BJFootballSessionState "LOBBY"|"COUNTDOWN"|"PLAY"|"FINISHED"
---@alias BJFootballTeam integer 1 or 2 ; a team always defends the goal with the same index
---@alias BJFootballWinner integer|"draw"

---@class BJFootballParticipant
---@field playerID integer
---@field playerName string
---@field team BJFootballTeam? nil in LOBBY, assigned when the countdown starts
---@field ready boolean
---@field ballReadyEpoch integer? acknowledged by the client's runner, independent of lobby ready
---@field ballReadyId string? normalized shared network identity for that acknowledged ball
---@field spawnPos {x: number, y: number, z: number}?
---@field spawnDir {x: number, y: number, z: number}?
---@field vehicleModel string? reported at ready, same pattern as the other grids
---@field goals integer goals scored for the participant's own team
---@field ownGoals integer goals the participant put into their own net
---@field touches integer accepted ball contacts this match
---@field lastTouchAt number? GetCurrentTime() of the last accepted contact
---@field leaderboardTeam integer? side when this participant entered active play, used to reject
---a win if a player changes sides before the final result

---@class BJFootballSession
---@field id string
---@field starterID integer
---@field state BJFootballSessionState
---@field createdAt number
---@field participants tablelib<integer, BJFootballParticipant> index playerID
---@field arena BJFootballArena deep copy taken at session build time, so editing the arena while a
---match runs never changes the live session
---@field settings table clone of arena.defaults, resolved once at session build time
---@field maxParticipants integer sum of both team spawn pools
---@field score table<integer, integer> indexed by team (1, 2)
---@field countdownEndsAt number? COUNTDOWN only
---@field startedAt number? set when the countdown elapses
---@field matchDeadlineAt number? wall-clock match end ; extended by the duration of every goal pause
---@field kickoffFreezeUntil number? no touch/goal is accepted before it (kickoffFreezeSec)
---@field goalPauseStartedAt number? set with the goal that opened the current reset pause
---@field goalPauseUntil number? ball reset pause after a goal (goalResetDelaySec) ; while it runs the
---match clock is frozen and every incoming goal/touch report is dropped
---@field ballEpoch integer bumped on every accepted goal, so the runner knows it must respawn the ball
---@field ballSpawnerID integer? the ONE participant whose client owns the live ball prop ; picked
---deterministically (smallest playerID) so two clients never spawn the same ball, and reassigned when
---that participant leaves/disconnects
---@field ball table? {vid: any, key: any} last ball object seen this epoch
---@field ballId string? normalised ball identity, used to detect a replaced ball prop
---@field lastTouch table? {playerID, playerName, team, at, vid, key} last accepted contact, source of
---the scorer / own-goal attribution of the next goal
---@field lastGoal table? accepted goal summary shipped to clients
---@field lastGoalAt number? GetCurrentTime() of the last accepted goal (goalDebounceSec)
---@field goalSeqs table<integer, integer>? per-reporter highest accepted event sequence. Per sender,
---not per session : every client runs its own goal monitor with its own sequence counter, so a
---global counter would let one client's report silently drop another's legitimate goal
---@field winner BJFootballWinner? set once state reaches FINISHED via a real result
---@field winReason string? "scoreLimit"|"timeUp"|"teamEmpty"
---@field finishedAt number?
---@field debugSolo boolean? staff-only one-player test session

local M = {
    dependencies = { "utils_activityBounds", "services_football", "services_vehiclePresets", "services_players", "utils_async", "services_identity",
        "services_permissions", "services_chat", "services_chatCommands", "services_lang", "services_vehicles",
        "services_footballGoals", "services_crews" },

    ---@type tablelib<string, BJFootballSession>
    sessions = Table(),
}

local MINIMUM_PARTICIPANTS = 2
local MIN_START_COUNTDOWN_SEC = 3
-- how long a contact still counts as "the last touch" when a goal is reported
local ATTRIBUTION_WINDOW_SEC = 15
-- how long the FINISHED snapshot stays around for the results screen before being torn down
local RESULT_KEEP_SEC = 10
-- The owner may still be waiting for the native spawn echo when cleanup starts.
local BALL_DRAIN_SECONDS = 5
local drainingArenas = {}
-- BeamMP vehicle creation is asynchronous on non-owner clients. Keep the kickoff closed until each
-- participant has observed the epoch's ball, but never let a missing client stall the match forever.
local BALL_SYNC_TIMEOUT_SEC = 8
local OOB_GOAL_PRIORITY_SEC = 0.4
local OOB_SPAWN_GRACE_SEC = 1.5
local OOB_RADIUS = 0.3 -- conservative centre clearance when the ball's actual radius is unavailable server-side

---@param playerID integer
---@param fallbackName string
---@return string
local function resolveDisplayName(playerID, fallbackName)
    return services_identity.getIdentityKey(playerID) or fallbackName
end

---@generic T
---@param value T
---@return T
local function copy(value)
    if value == nil then return nil end
    return table.deepcopy(value)
end

--- One namespace for every delayed task owned by a session. removeSession can then cancel all of
--- them without knowing each call site, and a stale callback can never run against a new session.
---@param session BJFootballSession
---@param name string
---@return string
local function sessionTaskKey(session, name)
    local id = type(session) == "table" and session.id or session
    return "BJFootballGrid-" .. tostring(id) .. "-" .. name
end

-- Publication is defined below the match logic.
local pushSessionUpdate, pushSessionTick, pushSessionsList

-- Participants, teams and spawn slots
---@param session BJFootballSession
---@return boolean
local function isJoinable(session)
    if session.state == "LOBBY" then return true end
    return session.state == "PLAY" and session.settings.allowJoinInProgress == true
end

--- A FINISHED session is inert (it only waits for its results-screen teardown), so it does not count
--- as "already playing" when a player opens or joins another one.
---@param playerID integer
---@return BJFootballSession?
local function findSessionByParticipant(playerID)
    return M.sessions:find(function(s)
        return s.state ~= "FINISHED" and s.participants[playerID] ~= nil
    end)
end

--- A retained FINISHED session is deliberately not joinable and does not count as "already
--- playing", but its participants still need a status snapshot to reopen the results panel after a
--- CEF reload. This lookup is only for that read path; the global finder above stays unchanged.
---@param playerID integer
---@return BJFootballSession?
local function findFinishedSessionByParticipant(playerID)
    return M.sessions:find(function(s)
        return s.state == "FINISHED" and s.participants[playerID] ~= nil
    end)
end

---@param session BJFootballSession
---@param playerID integer
---@param playerName string
local function addParticipant(session, playerID, playerName)
    session.participants[playerID] = {
        playerID = playerID,
        playerName = playerName,
        ready = false,
        ballReadyEpoch = nil,
        goals = 0,
        ownGoals = 0,
        touches = 0,
    }
end

---@param session BJFootballSession
---@param team BJFootballTeam
---@return integer
local function countTeam(session, team)
    local count = 0
    session.participants:forEach(function(p)
        if p.team == team then count = count + 1 end
    end)
    return count
end

--- Gives the incoming player the smaller side, a coin flip on a tie : this is what keeps the two
--- rosters within one player of each other when someone joins a match in progress. During COUNTDOWN
--- the full roster is split in one pass by assignTeams instead.
---@param session BJFootballSession
---@return BJFootballTeam
local function pickBalancedTeam(session)
    local team1, team2 = countTeam(session, 1), countTeam(session, 2)
    if team1 < team2 then return 1 end
    if team2 < team1 then return 2 end
    return math.random(0, 1) == 0 and 1 or 2
end

--- Round-robin over the team's own spawn pool, so a pool smaller than the roster stacks as few
--- players as possible instead of dropping the extra ones on the first slot.
---@param session BJFootballSession
---@param team BJFootballTeam
local function assignTeamSpawns(session, team)
    local pool = session.arena.teamSpawns and session.arena.teamSpawns[team] or {}
    if #pool == 0 then return end
    local slotIndex = 0
    session.participants:forEach(function(p)
        if p.team ~= team then return end
        slotIndex = slotIndex + 1
        local slot = pool[((slotIndex - 1) % #pool) + 1]
        p.spawnPos = copy(slot.pos)
        p.spawnDir = copy(slot.dir)
    end)
end

---@param session BJFootballSession
local function assignAllSpawns(session)
    assignTeamSpawns(session, 1)
    assignTeamSpawns(session, 2)
end

--- Gives one participant the first spawn of their team that nobody else is using (falling back to
--- the first slot when the pool is exhausted). Used for a join in progress : the players already on
--- the pitch keep their spawn points, only the newcomer is placed.
---@param session BJFootballSession
---@param participant BJFootballParticipant
local function assignSpawnForParticipant(session, participant)
    local pool = session.arena.teamSpawns and session.arena.teamSpawns[participant.team] or {}
    if #pool == 0 then return end
    local used = {}
    session.participants:forEach(function(other)
        if other == participant or other.team ~= participant.team or not other.spawnPos then return end
        used[other.spawnPos.x .. "|" .. other.spawnPos.y .. "|" .. other.spawnPos.z] = true
    end)
    local fallback
    for _, slot in ipairs(pool) do
        local key = slot.pos.x .. "|" .. slot.pos.y .. "|" .. slot.pos.z
        if not used[key] then
            participant.spawnPos, participant.spawnDir = copy(slot.pos), copy(slot.dir)
            return
        end
        fallback = fallback or slot
    end
    local slot = fallback or pool[1]
    participant.spawnPos, participant.spawnDir = copy(slot.pos), copy(slot.dir)
end

--- Splits the whole roster right before the countdown. The only place participant.team is written
--- for a fresh match : a shuffled order is dealt into the two sides, and on an odd roster the extra
--- seat goes to a random side so the size difference never exceeds one.
---@param session BJFootballSession
local function assignTeams(session)
    local ids = session.participants:keys()
    local n = #ids
    if n == 0 then return end

    local shuffled = {}
    for _, id in ipairs(ids) do shuffled[#shuffled + 1] = id end
    for i = #shuffled, 2, -1 do
        local j = math.random(i)
        shuffled[i], shuffled[j] = shuffled[j], shuffled[i]
    end

    local team1Size = math.floor(n / 2)
    if n % 2 == 1 then
        team1Size = team1Size + math.random(0, 1)
    end

    session.participants:forEach(function(p) p.team = nil end)
    for i, id in ipairs(shuffled) do
        session.participants[id].team = i <= team1Size and 1 or 2
    end
    assignAllSpawns(session)
end

---@param session BJFootballSession
---@return BJFootballTeam? emptyTeam the team with no participant left, nil when both sides still
---have someone (or the teams were not assigned yet)
local function emptyTeam(session)
    local team1, team2 = countTeam(session, 1), countTeam(session, 2)
    if team1 == 0 and team2 == 0 then return nil end
    if team1 == 0 then return 1 end
    if team2 == 0 then return 2 end
    return nil
end

--- Records one player's final match snapshot for the retained FINISHED results. Replaces an
--- existing row for the same player ID+name instead of appending a duplicate on reconnect/leave.
---@param session BJFootballSession
---@param departing BJFootballParticipant
local function recordDepartedParticipant(session, departing)
    if not departing then return end
    if services_footballGoals and services_footballGoals.recordMatchParticipantLeft then
        services_footballGoals.recordMatchParticipantLeft(session.id, departing)
    end
    local row = {
        playerID = departing.playerID, playerName = departing.playerName,
        displayName = resolveDisplayName(departing.playerID, departing.playerName),
        team = departing.team, goals = departing.goals or 0,
        ownGoals = departing.ownGoals or 0, touches = departing.touches or 0, left = true,
    }
    session.departedResultParticipants = session.departedResultParticipants or {}
    for i, existing in ipairs(session.departedResultParticipants) do
        if existing.playerID == row.playerID and existing.playerName == row.playerName then
            session.departedResultParticipants[i] = row
            return
        end
    end
    session.departedResultParticipants[#session.departedResultParticipants + 1] = row
end

-- Arena settings, reservations and drain
---@param arena BJFootballArena
---@return table
local function buildSettings(arena, overrides)
    local defaults = services_football.sanitizeDefaults(arena.defaults)
    overrides = type(overrides) == "table" and overrides or {}
    -- Only the supported match knobs may override defaults. Sanitize the merged value with the
    -- same server bounds as saved arena defaults; never write it back to the arena snapshot/source.
    local merged = table.clone(defaults)
    for _, key in ipairs({ "matchDurationSec", "scoreLimit", "countdown", "goalResetDelaySec",
        "kickoffFreezeSec", "respawnFreezeSec", "allowJoinInProgress", "gridReadyTimeout", "gridTimeout" }) do
        if overrides[key] ~= nil then merged[key] = overrides[key] end
    end
    -- goalCollision accepts only a real boolean override; anything else keeps the arena default.
    if type(overrides.goalCollision) == "boolean" then merged.goalCollision = overrides.goalCollision end
    local settings = services_football.sanitizeDefaults(merged)
    local presetId
    if overrides.vehiclePresetId ~= nil then
        presetId = tonumber(overrides.vehiclePresetId)
    else
        presetId = tonumber(arena.vehiclePresetId)
    end
    local preset = presetId and services_vehiclePresets.getById(presetId) or nil
    if preset and type(preset.entries) == "table" and #preset.entries > 0 then
        settings.vehiclePresetId = preset.id
        settings.vehiclePool = copy(preset.entries)
        settings.vehicleLabel = preset.name
        settings.randomizeVehiclePool = true
    end
    return settings
end

local function arenaReservationBounds(arena)
    if not arena.bounds then return nil end
    for _, prop in ipairs(arena.props or {}) do
        -- The server has no mesh collision extents. A sweep is solid regardless of its flag.
        if prop.kind == "sweep" or (prop.kind ~= "paint" and prop.solid ~= false) then return nil end
    end
    return utils_activityBounds.fromOrientedBox(arena.bounds)
end

local REASON_TO_ERROR_CODE = {
    occupied = "arenaOccupied",
    draining = "arenaDraining",
    overlap = "arenaOverlap",
    unknownBounds = "arenaUnknownBounds",
}

local REASON_TO_SERVER_LANG = {
    occupied = "football.error.arenaOccupied",
    draining = "football.error.arenaDraining",
    overlap = "football.error.arenaOverlap",
    unknownBounds = "football.error.arenaUnknownBounds",
}

local REASON_FALLBACK_TEXT = {
    occupied = "This football arena is currently occupied",
    draining = "This football arena is clearing after the previous match",
    overlap = "This football arena overlaps another active activity area",
    unknownBounds = "This football arena has unknown boundaries and cannot run alongside another activity",
}

local function localizeServer(ctxt, key, fallback)
    if services_lang and type(services_lang.get) == "function" then
        local lang = ctxt.sender and ctxt.sender.lang or nil
        local text = services_lang.get(key, lang)
        if type(text) == "string" and #text > 0 and text ~= key then
            return text
        end
    end
    return fallback
end

local function pruneDrainingArenas(now)
    local current = now or GetCurrentTime()
    local changed = false
    for sessionId, reservation in pairs(drainingArenas) do
        if current >= reservation.releaseAt then
            drainingArenas[sessionId] = nil
            changed = true
        end
    end
    return changed
end

local function notifyAvalancheLobbies()
    if services_avalancheGrid and type(services_avalancheGrid.refreshLobbies) == "function" then
        services_avalancheGrid.refreshLobbies()
    end
end

local function drainArena(session)
    drainingArenas[session.id] = {
        arenaId = session.arena.id,
        bounds = arenaReservationBounds(session.arena),
        releaseAt = GetCurrentTime() + BALL_DRAIN_SECONDS,
    }
end

local function classifyArenaUnavailableReason(arena)
    if not arena then return nil end
    local arenaId = arena.id
    local bounds = arenaReservationBounds(arena)
    local now = GetCurrentTime()

    -- 1. Direct same-arena occupation takes precedence over indirect geometry conflicts.
    if M.sessions:find(function(session)
        return session.state ~= "FINISHED" and session.arena.id == arenaId
    end) then
        return "occupied"
    end

    -- 2. Direct same-arena drain takes precedence over indirect geometry conflicts.
    for _, reservation in pairs(drainingArenas) do
        if now < reservation.releaseAt and reservation.arenaId == arenaId then
            return "draining"
        end
    end

    -- 3. Indirect zone overlap (or unknown bounds fail-safe) against other Football sessions/drains.
    local unknownConflict = false
    M.sessions:forEach(function(session)
        if session.state == "FINISHED" or session.arena.id == arenaId then return end
        local otherBounds = arenaReservationBounds(session.arena)
        if utils_activityBounds.overlaps(bounds, otherBounds) then
            if not bounds or not otherBounds then
                if unknownConflict ~= "overlap" then unknownConflict = true end
            else
                unknownConflict = "overlap"
            end
        end
    end)
    if unknownConflict == "overlap" then return "overlap" end

    for _, reservation in pairs(drainingArenas) do
        if now < reservation.releaseAt and reservation.arenaId ~= arenaId
            and utils_activityBounds.overlaps(bounds, reservation.bounds) then
            if not bounds or not reservation.bounds then
                unknownConflict = true
            else
                return "overlap"
            end
        end
    end

    -- 4. Indirect conflict against Avalanche slots.
    if services_avalancheGrid and type(services_avalancheGrid.conflictsWithArenaBounds) == "function"
        and services_avalancheGrid.conflictsWithArenaBounds(bounds) then
        if not bounds then
            unknownConflict = true
        else
            return "overlap"
        end
    end

    if unknownConflict then return "unknownBounds" end
    return nil
end

local function buildArenaAvailability()
    local availability = {}
    local arenas = services_football and type(services_football.getArenas) == "function"
        and services_football.getArenas() or nil
    if type(arenas) ~= "table" then return availability end
    for _, arena in ipairs(arenas) do
        if type(arena) == "table" and arena.id ~= nil then
            local reason = classifyArenaUnavailableReason(arena)
            availability[#availability + 1] = {
                arenaId = arena.id,
                available = reason == nil,
                reason = reason,
            }
        end
    end
    return availability
end

local function conflictsWithArenaBounds(bounds, arenaId)
    local now = GetCurrentTime()
    for _, reservation in pairs(drainingArenas) do
        if now < reservation.releaseAt
            and (reservation.arenaId == arenaId or utils_activityBounds.overlaps(bounds, reservation.bounds)) then
            return true
        end
    end
    return M.sessions:find(function(session)
        return session.state ~= "FINISHED" and (session.arena.id == arenaId
            or utils_activityBounds.overlaps(bounds, arenaReservationBounds(session.arena)))
    end) ~= nil
end

-- Ball ownership, network identity and epoch
--- Normalises a ball VID/key pair into a comparable identity string. nil when the report carries no
--- usable id at all (such a report is dropped : it cannot be tied to the live ball).
---@param vid any
---@param key any
---@return string?
local function ballRefId(vid, key)
    if vid == nil then return nil end
    if type(vid) == "string" and #vid == 0 then return nil end
    return tostring(vid) .. "|" .. tostring(key or "")
end

local function findOwnerBall(session, vid)
    local player = services_players.players:find(function(p) return p.playerID == session.ballSpawnerID end)
    if not player or not player.vehicles then return nil end
    return player.vehicles:find(function(v)
        return tostring(v.vid) == tostring(vid) and v.jbeam == session.arena.ballModel
    end)
end

local function serverBallPosition(session)
    local reportVID = session.oobBallVID or session.ball and session.ball.vid
    local entry = findOwnerBall(session, reportVID)
    if not entry or not MP.GetPositionRaw then return nil end
    local ok, raw, err = pcall(MP.GetPositionRaw, session.ballSpawnerID, entry.vehicleID)
    if not ok or (err ~= nil and err ~= "") or type(raw) ~= "table" then return nil end
    return raw.pos
end

local function ownerHasBall(session, vid)
    if type(vid) ~= "number" and type(vid) ~= "string" then return false end
    return findOwnerBall(session, vid) ~= nil
end

--- Deterministic ball owner choice : the connected participant with the smallest playerID. A rule
--- like this (rather than "whoever asks first") keeps every client agreeing on exactly one owner, and
--- makes the start case (single starter) trivially the starter itself.
---@param session BJFootballSession
---@return integer? playerID
local function pickBallSpawner(session)
    local pick
    session.participants:forEach(function(p)
        if not pick or p.playerID < pick then pick = p.playerID end
    end)
    return pick
end

--- Tells the current ball owner that the ball must be reset (or created if it has no local object) :
--- either the ball epoch just changed (a goal) or ownership was just handed to this participant.
--- The snapshot carries the same information; this is the explicit low-payload nudge.
---@param session BJFootballSession
local function notifyBallReplace(session)
    local ownerID = session.ballSpawnerID
    if not ownerID or not session.participants[ownerID] then return end
    if session.state ~= "PLAY" then return end
    communications_tx.sendToPlayer(ownerID, "footballBallReplace", {
        sessionId = session.id,
        epoch = session.ballEpoch or 0,
        goalResetSecondsLeft = session.goalPauseUntil and
            math.max(0, math.ceil(session.goalPauseUntil - GetCurrentTime())) or 0,
        ballModel = session.arena.ballModel,
        ballConfig = session.arena.ballConfig,
        ballSpawn = copy(session.arena.ballSpawn),
    })
end

--- Hands the ball to the deterministic owner again after the previous one left / disconnected. The
--- epoch is deliberately NOT bumped : the ball prop of a gone player is cleaned up by BeamMP itself,
--- and the new owner spawns the current epoch's ball because it has none yet.
---@param session BJFootballSession
---@param previousID integer?
local function reassignBallSpawner(session, previousID)
    local nextID = pickBallSpawner(session)
    if session.ballSpawnerID ~= nextID then
        session.ballSpawnerID = nextID
        session.ball = nil
        session.ballId = nil
        session.oobBallVID = nil
        session.oobExpectedVID = nil
        session.oobPending = nil
        session.resetReason = nil
        session.oobGraceUntil = GetCurrentTime() + OOB_SPAWN_GRACE_SEC
        session.lastTouch = nil
        session.ballEpoch = session.ballEpoch or 0
    end
    if previousID and previousID ~= nextID then
        notifyBallReplace(session)
    end
end

--- Remembers the current ball; bounded arenas can verify BeamMP owner and epoch identity.
---@param session BJFootballSession
---@param playerID integer
---@param vid any
---@param key any
---@return boolean
local function bindBall(session, playerID, vid, key)
    local id = ballRefId(vid, key)
    if not id then return false end
    if session.arena.bounds then
        if key ~= "football" or not ownerHasBall(session, vid) then return false end
        if session.ballId then
            if session.ballId ~= id then return false end
        elseif playerID ~= session.ballSpawnerID or tostring(vid) == tostring(session.oobExpectedVID) then
            return false
        end
    end
    if session.ballId and session.ballId ~= id then
        session.lastTouch = nil
    end
    session.ballId = id
    session.ball = { vid = vid, key = key }
    return true
end

local function advanceBallEpoch(session, now)
    -- Resetting the kick can move the existing BeamMP object in place. Preserve only a
    -- known ball still registered to this owner so clients can report the next goal
    -- immediately, even before the owner's next identity update.
    local vid = session.ball and session.ball.vid
    session.oobExpectedVID = session.oobBallVID or (session.arena.bounds and vid or nil)
    if session.arena.bounds and vid and ownerHasBall(session, vid) then
        session.oobBallVID = vid
    else
        session.ball, session.ballId, session.oobBallVID = nil, nil, nil
    end
    session.ballEpoch = session.ballEpoch + 1
    session.lastTouch, session.oobPending = nil, nil
    session.oobGraceUntil = now + OOB_SPAWN_GRACE_SEC
end

--- The match ball is a mode-owned prop, not one of the player's cars: it must not be rejected by
--- the group's vehicleCap, because BeamMP deletes a rejected spawn instantly and the ball owner
--- would then retry it forever (the observed ball spawn loop). Deliberately narrow: only the
--- session's designated ball owner, only the arena's own ball model, only while the session is in
--- COUNTDOWN/PLAY. Anything else still goes through the normal vehicle policy.
---@param player BJSPlayer
---@param jbeam string
---@return boolean
local function isModeOwnedBallSpawn(player, jbeam)
    if type(jbeam) ~= "string" or #jbeam == 0 or not player then return false end
    local session = M.sessions:find(function(s)
        return (s.state == "COUNTDOWN" or s.state == "PLAY") and s.ballSpawnerID == player.playerID
    end)
    if not session or not session.arena or session.arena.ballModel ~= jbeam then return false end
    -- Exactly one game-owned ball: the exemption is not a general cap bypass for the model. The
    -- incoming spawn has not been added yet, so a count above zero means the previous ball still
    -- exists (or a duplicate was requested). After BeamMP's real delete removes it, a legitimate
    -- replacement/reset spawn is allowed again; ownership transfer naturally starts at zero for
    -- the new owner.
    local count = 0
    local vehicles = player.vehicles
    if vehicles then
        if type(vehicles.forEach) == "function" then
            vehicles:forEach(function(v)
                if v and not v.isAi and v.jbeam == jbeam then count = count + 1 end
            end)
        else
            for _, v in pairs(vehicles) do
                if v and not v.isAi and v.jbeam == jbeam then count = count + 1 end
            end
        end
    end
    return count == 0
end

-- If COUNTDOWN timed out before the owner could acknowledge the ball, allow it to establish
-- identity in PLAY. Only a network vehicle actually owned by the selected player is eligible.
local function footballBallIdentity(ctxt, sessionId, epoch, vid, key)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "PLAY" or not session.arena.bounds or
        ctxt.senderID ~= session.ballSpawnerID or tonumber(epoch) ~= session.ballEpoch or
        key ~= "football" or
        (type(vid) ~= "string" and type(vid) ~= "number") then return end
    if (session.oobBallVID and ownerHasBall(session, session.oobBallVID))
        or not ownerHasBall(session, vid) or
        (session.oobExpectedVID and tostring(vid) ~= tostring(session.oobExpectedVID) and
            ownerHasBall(session, session.oobExpectedVID)) or
        not serverBallPosition({ oobBallVID = vid, ballSpawnerID = ctxt.senderID,
            arena = session.arena }) then return end
    session.oobBallVID = vid
    local ballId = ballRefId(vid, key)
    if session.ballId ~= ballId then session.lastTouch = nil end
    session.ball = { vid = vid, key = key }
    session.ballId = ballId
    session.oobGraceUntil = GetCurrentTime() + OOB_SPAWN_GRACE_SEC
end

local function outsideBounds(bounds, pos, radius)
    if not bounds or type(pos) ~= "table" then return false end
    local x, y, z = tonumber(pos.x or pos[1]), tonumber(pos.y or pos[2]), tonumber(pos.z or pos[3])
    if not x or not y or not z or x ~= x or y ~= y or z ~= z then return false end
    local angle = math.rad(bounds.yaw)
    local dx, dy = x - bounds.center.x, y - bounds.center.y
    local localX = dx * math.cos(angle) + dy * math.sin(angle)
    local localY = -dx * math.sin(angle) + dy * math.cos(angle)
    radius = radius or OOB_RADIUS
    -- The whole ball must be out of the permitted volume, not merely touching a face.
    return math.abs(localX) > bounds.width / 2 + radius or
        math.abs(localY) > bounds.length / 2 + radius or
        z < bounds.center.z - radius or z > bounds.center.z + bounds.height + radius
end

-- An owner observation is only a wake-up call: validate the live BeamMP position on the
-- server. The server does not have collision geometry/radius or a fully trusted physics
-- simulation; the synced position ultimately still originates from the owner.
local function footballOutOfBounds(ctxt, sessionId, epoch, vid, key)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "PLAY" or not session.arena.bounds or
        not session.participants[ctxt.senderID] or ctxt.senderID ~= session.ballSpawnerID or
        tonumber(epoch) ~= session.ballEpoch or session.goalPauseUntil or session.oobPending then return end
    local now = GetCurrentTime()
    if (session.kickoffFreezeUntil and now < session.kickoffFreezeUntil) or
        now < (session.oobGraceUntil or 0) or not session.oobBallVID or
        vid ~= session.oobBallVID or key ~= "football" or
        not ownerHasBall(session, vid) then return end
    if not outsideBounds(session.arena.bounds, serverBallPosition(session)) then return end
    -- Let in-flight goal reports win, including a fast crossing through a goal/net and beyond
    -- the boundary in the same rendered frame. A goal clears the pending OOB candidate.
    session.oobPending = { epoch = session.ballEpoch, id = session.oobBallVID, at = now }
    local pending = session.oobPending
    -- utils_async.delayTask reuses the existing task function when the key is already present; a
    -- stale OOB candidate from this epoch (e.g. cleared by a goal) must not keep its old closure.
    utils_async.removeTask(sessionTaskKey(sessionId, "oob"))
    utils_async.delayTask(function()
        local live = M.sessions[sessionId]
        if not live or live.oobPending ~= pending then return end
        local function discard()
            -- Only this exact candidate may be cleared. A goal/owner change/epoch change may already
            -- have replaced or cleared it; never touch that newer state.
            if live.oobPending == pending then live.oobPending = nil end
        end
        if live.state ~= "PLAY" or live.goalPauseUntil or live.ballEpoch ~= epoch or
            live.oobBallVID ~= pending.id or live.ballSpawnerID ~= ctxt.senderID or
            not ownerHasBall(live, live.oobBallVID) then
            return discard()
        end
        if not outsideBounds(live.arena.bounds, serverBallPosition(live)) then
            -- Re-entered / position temporarily unavailable: release the candidate so a later OOB
            -- in the same epoch can be reported. The old code left it stuck forever.
            return discard()
        end
        local resetAt = GetCurrentTime()
        -- Commit pause/epoch before sending anything: goal and duplicate OOB reports now fail.
        live.goalPauseStartedAt = resetAt
        live.goalPauseUntil = resetAt + math.max(0.75, live.settings.goalResetDelaySec)
        live.resetReason = "outOfBounds"
        advanceBallEpoch(live, resetAt)
        notifyBallReplace(live)
        pushSessionTick(live)
    end, OOB_GOAL_PRIORITY_SEC, sessionTaskKey(sessionId, "oob"))
end

-- Match phases and timers
---@param session BJFootballSession
local function removeSession(session)
    if session.state == "COUNTDOWN" or session.state == "PLAY" then drainArena(session) end
    -- A map change/server-side teardown without endMatch has no known result: discard provisional
    -- eligibility instead of inventing wins, draws, or losses.
    if services_footballGoals and services_footballGoals.discardMatch then
        services_footballGoals.discardMatch(session.id)
    end
    utils_async.removeTask(sessionTaskKey(session, "gridTimeout"))
    utils_async.removeTask(sessionTaskKey(session, "readyTimeout"))
    utils_async.removeTask(sessionTaskKey(session, "countdown"))
    utils_async.removeTask(sessionTaskKey(session, "ballSyncTimeout"))
    utils_async.removeTask(sessionTaskKey(session, "cleanup"))
    utils_async.removeTask(sessionTaskKey(session, "oob"))
    session.participants:forEach(function(_, playerID)
        communications_tx.sendToPlayer(playerID, "footballSessionRemoved", session.id)
    end)
    M.sessions[session.id] = nil
    pushSessionsList()
    notifyAvalancheLobbies()
end

--- Resumes after the goal reset pause : the clock lost during the pause is handed back to the match.
---@param session BJFootballSession
local function resumeGoalPause(session)
    local now = GetCurrentTime()
    if session.matchDeadlineAt and session.goalPauseStartedAt then
        session.matchDeadlineAt = session.matchDeadlineAt +
            math.max(0, now - session.goalPauseStartedAt)
    end
    session.goalPauseStartedAt = nil
    session.goalPauseUntil = nil
    session.resetReason = nil
    -- The post-goal reset pause itself is the freeze window. Applying kickoffFreezeSec again here
    -- stacked two independent delays (typically 3s reset + 2s kickoff), leaving cars frozen/ghosted
    -- for ~5 seconds after a goal.
    session.kickoffFreezeUntil = nil
end

---@param session BJFootballSession
---@param winner BJFootballWinner
---@param reason string
local function endMatch(session, winner, reason)
    if session.state == "FINISHED" then return end
    drainArena(session)
    session.state = "FINISHED"
    session.winner = winner
    session.winReason = reason
    session.finishedAt = GetCurrentTime()
    -- This is an append-only, deduplicated leaderboard snapshot. Failure must not affect gameplay.
    if services_footballGoals and services_footballGoals.recordFinishedMatch then
        local saved, err = pcall(services_footballGoals.recordFinishedMatch, session)
        if not saved then LogError("football match leaderboard: " .. tostring(err)) end
    end
    session.goalPauseStartedAt = nil
    session.goalPauseUntil = nil
    session.resetReason = nil
    session.kickoffFreezeUntil = nil
    pushSessionUpdate(session)
    pushSessionsList()
    notifyAvalancheLobbies()
    utils_async.delayTask(function()
        local live = M.sessions[session.id]
        if live then removeSession(live) end
    end, RESULT_KEEP_SEC, sessionTaskKey(session, "cleanup"))
end

---@param sessionId string
local function beginMatch(sessionId)
    local session = M.sessions[sessionId]
    if not session or session.state ~= "COUNTDOWN" then return end
    -- a roster that lost a side during the countdown cannot play : tear the lobby down instead of
    -- starting a one-sided "match"
    if not session.debugSolo and
        (session.participants:length() < MINIMUM_PARTICIPANTS or emptyTeam(session)) then
        return removeSession(session)
    end

    local now = GetCurrentTime()
    session.state = "PLAY"
    session.countdownEndsAt = nil
    session.startedAt = now
    session.matchDeadlineAt = now + session.settings.matchDurationSec
    session.kickoffFreezeUntil = session.settings.kickoffFreezeSec > 0 and
        now + session.settings.kickoffFreezeSec or nil
    session.goalPauseStartedAt = nil
    session.goalPauseUntil = nil
    session.resetReason = nil
    session.score = { 0, 0 }
    session.ballEpoch = session.ballEpoch or 1
    -- Keep the identity established by the owner during COUNTDOWN's ball-ready handshake.
    -- The ball itself is reused when PLAY begins; clearing its identity would permit an
    -- unrelated same-model car to claim the first out-of-bounds report.
    session.lastTouch = nil
    session.lastGoal = nil
    session.lastGoalAt = nil
    session.goalSeqs = {}
    if session.arena.bounds and session.ball and ownerHasBall(session, session.ball.vid) then
        session.oobBallVID = session.ball.vid
    end
    session.oobPending = nil
    session.oobGraceUntil = now + OOB_SPAWN_GRACE_SEC
    -- the ball owner survives between matches, but a stale id (a player who left during the lobby)
    -- must never leave the session without a spawner
    if not session.ballSpawnerID or not session.participants[session.ballSpawnerID] then
        session.ballSpawnerID = pickBallSpawner(session)
    end
    session.winner = nil
    session.winReason = nil
    session.finishedAt = nil
    session.participants:forEach(function(p)
        p.leaderboardTeam = p.team
        if not session.debugSolo then
            if services_footballGoals and services_footballGoals.captureMatchParticipant then
                services_footballGoals.captureMatchParticipant(session.id, p.playerID, p.leaderboardTeam)
            end
        end
        p.goals = 0
        p.ownGoals = 0
        p.touches = 0
        p.lastTouchAt = nil
    end)
    pushSessionsList()
    pushSessionUpdate(session)
end

local function tryBeginMatch(session)
    if not session or session.state ~= "COUNTDOWN" or not session.countdownElapsed then return end
    if session.ballId and session.participants:every(function(p)
        return p.ballReadyEpoch == session.ballEpoch and p.ballReadyId == session.ballId
    end) then
        utils_async.removeTask(sessionTaskKey(session, "ballSyncTimeout"))
        beginMatch(session.id)
    end
end

---@param session BJFootballSession
local function beginCountdown(session)
    utils_async.removeTask(sessionTaskKey(session, "gridTimeout"))
    utils_async.removeTask(sessionTaskKey(session, "readyTimeout"))
    session.state = "COUNTDOWN"
    assignTeams(session)
    session.ballEpoch = 1
    session.ball = nil
    session.ballId = nil
    session.oobBallVID = nil
    session.oobExpectedVID = nil
    session.oobPending = nil
    session.participants:forEach(function(p) p.ballReadyEpoch = nil end)
    -- A real kickoff countdown is required even when an older saved arena configured zero seconds.
    session.settings.countdown = math.clamp(math.floor(tonumber(session.settings.countdown) or 5),
        MIN_START_COUNTDOWN_SEC, 60)
    session.countdownEndsAt = GetCurrentTime() + session.settings.countdown
    pushSessionsList()
    pushSessionUpdate(session)
    utils_async.delayTask(function()
        local live = M.sessions[session.id]
        if not live or live.state ~= "COUNTDOWN" then return end
        live.countdownElapsed = true
        tryBeginMatch(live)
        if live.state == "COUNTDOWN" then
            utils_async.delayTask(function() beginMatch(session.id) end, BALL_SYNC_TIMEOUT_SEC,
                sessionTaskKey(session, "ballSyncTimeout"))
        end
    end, session.settings.countdown,
        sessionTaskKey(session, "countdown"))
end

---@param session BJFootballSession
local tryStartFromLobby

local function updateReadyState(session)
    if session.state ~= "LOBBY" then return end
    local allReady = session.participants:length() >= MINIMUM_PARTICIPANTS and
        session.participants:every(function(p) return p.ready == true end)
    local key = sessionTaskKey(session, "readyTimeout")
    if allReady and not session.allReadyAt then
        session.allReadyAt = GetCurrentTime()
        if session.settings.gridReadyTimeout <= 0 then
            tryStartFromLobby(session)
        else
            utils_async.delayTask(function() tryStartFromLobby(session) end,
                session.settings.gridReadyTimeout, key)
        end
    elseif not allReady and session.allReadyAt then
        session.allReadyAt = nil
        utils_async.removeTask(key)
    end
end

tryStartFromLobby = function(session)
    if session.state ~= "LOBBY" or session.participants:length() < MINIMUM_PARTICIPANTS or
        not session.participants:every(function(p) return p.ready == true end) then return end
    updateReadyState(session)
    if session.settings.gridReadyTimeout > 0 and
        (not session.allReadyAt or GetCurrentTime() - session.allReadyAt < session.settings.gridReadyTimeout) then
        return
    end
    utils_async.removeTask(sessionTaskKey(session, "gridTimeout"))
    utils_async.removeTask(sessionTaskKey(session, "readyTimeout"))
    beginCountdown(session)
end

local function onGridTimeout(sessionId)
    local session = M.sessions[sessionId]
    if not session or session.state ~= "LOBBY" then return end
    local kicked = session.participants:filter(function(p) return not p.ready end):values()
    local previousBallSpawnerID = session.ballSpawnerID
    session.participants = session.participants:filter(function(p) return p.ready end, true)
    for _, participant in ipairs(kicked) do
        communications_tx.sendToPlayer(participant.playerID, "footballSessionRemoved", session.id)
    end
    -- The old owner may have been among the unready players removed above. Reassign while the
    -- updated roster is already in place, before the countdown publishes the session snapshot.
    if previousBallSpawnerID and not session.participants[previousBallSpawnerID] then
        reassignBallSpawner(session, previousBallSpawnerID)
    end
    if session.participants:length() < MINIMUM_PARTICIPANTS then return removeSession(session) end
    if not session.participants[session.starterID] then session.starterID = session.participants:keys()[1] end
    beginCountdown(session)
end

---@param session BJFootballSession
local function tickMatch(session)
    local now = GetCurrentTime()
    if session.goalPauseUntil then
        if now >= session.goalPauseUntil then resumeGoalPause(session) end
        return
    end
    if session.matchDeadlineAt and now >= session.matchDeadlineAt then
        local team1, team2 = session.score[1] or 0, session.score[2] or 0
        if team1 == team2 then
            endMatch(session, "draw", "timeUp")
        else
            endMatch(session, team1 > team2 and 1 or 2, "timeUp")
        end
    end
end

-- This is deliberately distinct from footballReady: lobby opt-in does not claim that the game world
-- or synchronized ball has loaded. A participant confirms only after its runner resolves the actual
-- local object for the current kickoff epoch. Countdown expiry starts immediately when all ack, with
-- a bounded fallback in case BeamMP never delivers a replica to one client.
local function footballBallReady(ctxt, sessionId, epoch, ballVID, ballKey)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "COUNTDOWN" or tonumber(epoch) ~= session.ballEpoch then return end
    local participant = session.participants[ctxt.senderID]
    if not participant then return end
    if type(ballVID) ~= "string" and type(ballVID) ~= "number" then return end
    local ballId = ballRefId(ballVID, ballKey)
    if not ballId then return end
    if ctxt.senderID == session.ballSpawnerID then
        -- Only the designated owner establishes identity. Replicas can acknowledge only that exact
        -- identity, never a stale same-model object owned by a previous match/client.
        if session.ballId and session.ballId ~= ballId then return end
        if not session.ballId then
            if session.arena.bounds and not ownerHasBall(session, ballVID) then return end
            session.ball = { vid = ballVID, key = ballKey }
            session.ballId = ballId
            session.oobBallVID = ballVID
            pushSessionUpdate(session)
        end
    elseif not session.ballId or session.ballId ~= ballId then
        return
    end
    participant.ballReadyEpoch = session.ballEpoch
    participant.ballReadyId = ballId
    tryBeginMatch(session)
end

-- Contact, goal validation and leaderboard
--- footballTouch(sessionId, ballVID, ballKey) or footballTouch(sessionId, { vid, key })
---@param ballArg any
---@param keyArg any
---@return any vid, any key
local function normalizeTouchArgs(ballArg, keyArg)
    if type(ballArg) == "table" then
        return ballArg.vid or ballArg.id, ballArg.key
    end
    return ballArg, keyArg
end

--- footballGoal(sessionId, defendedTeam, ballVID, ballKey, seq) or
--- footballGoal(sessionId, { defendedTeam, vid, key, seq }) ; both shapes are accepted.
---@param teamArg any
---@param ballArg any
---@param keyArg any
---@param seqArg any
---@return integer? defendedTeam, any vid, any key, integer? seq
local function normalizeGoalArgs(teamArg, ballArg, keyArg, seqArg)
    if type(teamArg) == "table" then
        local payload = teamArg
        local ball = type(payload.ball) == "table" and payload.ball or payload
        return tonumber(payload.defendedTeam or payload.team), ball.vid or ball.id, ball.key,
            tonumber(payload.seq or payload.sequence)
    end
    if type(ballArg) == "table" then
        return tonumber(teamArg), ballArg.vid or ballArg.id, ballArg.key, tonumber(keyArg or seqArg)
    end
    return tonumber(teamArg), ballArg, keyArg, tonumber(seqArg)
end

--- Ball contact report from a participant's own client. This is the only source of "who touched the
--- ball last", which is what turns the next goal into a scorer or an own goal. Rate limited per
--- player (touchCooldownMs) so a spamming client cannot flood the session, and stored without a
--- push : the 1 Hz onSlowUpdate publishes lastTouch with the rest of the payload.
---@param ctxt BJSContext
---@param sessionId string
---@param ballVID any
---@param ballKey any
local function footballTouch(ctxt, sessionId, ballVID, ballKey, ballEpoch)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "PLAY" then return end
    local participant = session.participants[ctxt.senderID]
    if not participant or participant.team == nil then return end

    local now = GetCurrentTime()
    -- no contact can happen while the ball is parked (goal reset) or frozen (kickoff)
    if session.goalPauseUntil then return end
    if session.kickoffFreezeUntil and now < session.kickoffFreezeUntil then return end

    if type(ballVID) == "table" then ballEpoch = ballVID.epoch end
    if ballEpoch ~= nil and tonumber(ballEpoch) ~= session.ballEpoch then return end
    local vid, key = normalizeTouchArgs(ballVID, ballKey)
    local cooldown = session.settings.touchCooldownMs / 1000
    if participant.lastTouchAt and now - participant.lastTouchAt < cooldown then return end
    if not bindBall(session, ctxt.senderID, vid, key) then return end

    participant.lastTouchAt = now
    participant.touches = (participant.touches or 0) + 1
    session.lastTouch = {
        playerID = participant.playerID,
        playerName = resolveDisplayName(participant.playerID, participant.playerName),
        team = participant.team,
        at = now,
        vid = vid,
        key = key,
    }
end

--- Goal report from a participant's own client (goal-line crossing is detected client-side, the
--- result is resolved here).
---   * score is always awarded to the team OPPOSITE to defendedTeam
---   * scorer / own goal come from the recent lastTouch, never from the report itself
---   * a report is dropped when it is outside PLAY, during the goal reset / kickoff freeze, inside
---     goalDebounceSec of the previous goal, or when its seq is not higher than that same reporter's
---     last accepted one (every client runs its own monitor with its own sequence counter)
---   * the accepted goal keeps the ball owner and bumps the epoch : notifyBallReplace tells that same
---     owner to recreate the prop
---@param ctxt BJSContext
---@param sessionId string
---@param defendedTeam any
---@param ballVID any
---@param ballKey any
---@param seq any
local function footballGoal(ctxt, sessionId, defendedTeam, ballVID, ballKey, seq, ballEpoch)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "PLAY" then return end
    if not session.participants[ctxt.senderID] then return end

    if type(defendedTeam) == "table" then ballEpoch = defendedTeam.epoch end
    if ballEpoch ~= nil and tonumber(ballEpoch) ~= session.ballEpoch then return end
    local defended, vid, key, sequence = normalizeGoalArgs(defendedTeam, ballVID, ballKey, seq)
    if defended ~= 1 and defended ~= 2 then return end

    local now = GetCurrentTime()
    if session.goalPauseUntil then return end
    if session.kickoffFreezeUntil and now < session.kickoffFreezeUntil then return end
    if session.lastGoalAt and now - session.lastGoalAt < session.settings.goalDebounceSec then return end
    session.goalSeqs = session.goalSeqs or {}
    local reporterSeq = session.goalSeqs[ctxt.senderID]
    if sequence and reporterSeq and sequence <= reporterSeq then return end
    if not bindBall(session, ctxt.senderID, vid, key) then return end

    local scoringTeam = defended == 1 and 2 or 1
    session.score[scoringTeam] = (session.score[scoringTeam] or 0) + 1

    -- attribution : only a contact inside ATTRIBUTION_WINDOW_SEC still belongs to this goal
    local scorerID, scorerName, ownGoal
    local touch = session.lastTouch
    if touch and now - touch.at <= ATTRIBUTION_WINDOW_SEC then
        local scorer = session.participants[touch.playerID]
        if scorer then
            scorerID = scorer.playerID
            scorerName = resolveDisplayName(scorer.playerID, scorer.playerName)
            ownGoal = scorer.team ~= scoringTeam
            if ownGoal then
                scorer.ownGoals = (scorer.ownGoals or 0) + 1
            else
                scorer.goals = (scorer.goals or 0) + 1
            end
        end
    end

    session.lastGoal = {
        team = scoringTeam,
        defendedTeam = defended,
        scorerID = scorerID,
        scorerName = scorerName,
        ownGoal = ownGoal == true,
        at = now,
        seq = sequence,
        vid = vid,
        key = key,
        score = { session.score[1], session.score[2] },
    }
    session.lastGoalAt = now
    if sequence then session.goalSeqs[ctxt.senderID] = sequence end
    -- Only an accepted, attributed goal by the scoring team enters the permanent board.
    -- Persistence must never interrupt the match's score/reset lifecycle if storage fails.
    if scorerID and not ownGoal then
        local saved, err = pcall(services_footballGoals.recordAcceptedGoal,
            session.id, session.ballEpoch, scorerID)
        if not saved then LogError("football goals leaderboard: " .. tostring(err)) end
    end
    advanceBallEpoch(session, now)

    if session.score[scoringTeam] >= session.settings.scoreLimit then
        return endMatch(session, scoringTeam, "scoreLimit")
    end
    session.goalPauseStartedAt = now
    session.goalPauseUntil = now + session.settings.goalResetDelaySec
    session.resetReason = "goal"
    -- same owner, new epoch : tell it explicitly to swap the ball prop
    notifyBallReplace(session)
    pushSessionTick(session)
end

-- Full snapshots, compact ticks and lobby browser
---@param arena BJFootballArena
---@return table
local function buildArenaPayload(arena)
    return {
        arenaId = arena.id,
        name = arena.name,
        ballModel = arena.ballModel,
        ballConfig = arena.ballConfig,
        vehiclePresetId = arena.vehiclePresetId,
        ballSpawn = copy(arena.ballSpawn),
        teamSpawns = {
            copy(arena.teamSpawns and arena.teamSpawns[1]) or {},
            copy(arena.teamSpawns and arena.teamSpawns[2]) or {},
        },
        goals = {
            copy(arena.goals and arena.goals[1]),
            copy(arena.goals and arena.goals[2]),
        },
        bounds = copy(arena.bounds),
        props = copy(arena.props) or {},
    }
end

---@param session BJFootballSession
---@return table
local function summarize(session)
    local starter = session.participants[session.starterID]
    return {
        id = session.id,
        arenaId = session.arena.id,
        state = session.state,
        joinable = isJoinable(session),
        arenaName = session.arena.name,
        starterName = starter and resolveDisplayName(starter.playerID, starter.playerName) or nil,
        participantCount = session.participants:length(),
        maxParticipants = session.maxParticipants,
        scoreLimit = session.settings.scoreLimit,
    }
end

---@param session BJFootballSession
---@return table
local function buildPayload(session)
    local now = GetCurrentTime()
    local arena = session.arena
    -- while a goal reset runs the match clock is frozen : the displayed remaining time is measured
    -- from the moment the pause started, not from "now"
    local clock = session.goalPauseStartedAt or now

    local participants = {}
    session.participants:forEach(function(p)
        participants[#participants + 1] = {
            playerID = p.playerID,
            playerName = p.playerName,
            displayName = resolveDisplayName(p.playerID, p.playerName),
            team = p.team,
            ready = p.ready == true,
            spawnPos = copy(p.spawnPos),
            spawnDir = copy(p.spawnDir),
            vehicleModel = p.vehicleModel,
            goals = p.goals or 0,
            ownGoals = p.ownGoals or 0,
            touches = p.touches or 0,
        }
    end)
    table.sort(participants, function(a, b) return a.playerID < b.playerID end)

    local starter = session.participants[session.starterID]
    local payload = {
        id = session.id,
        arenaId = arena.id,
        state = session.state,
        joinable = isJoinable(session),
        starterID = session.starterID,
        starterName = starter and resolveDisplayName(starter.playerID, starter.playerName) or nil,
        arenaName = arena.name,
        createdAt = session.createdAt,
        participantCount = session.participants:length(),
        maxParticipants = session.maxParticipants,
        settings = copy(session.settings),
        score = { session.score[1] or 0, session.score[2] or 0 },
        scoreLimit = session.settings.scoreLimit,
        arena = buildArenaPayload(arena),
        ballSpawnerID = session.ballSpawnerID,
        ballEpoch = session.ballEpoch,
        ball = copy(session.ball),
        lastTouch = copy(session.lastTouch),
        lastGoal = copy(session.lastGoal),
        resetReason = session.resetReason or false,
        participants = participants,
        winner = session.winner,
        winReason = session.winReason,
        finishedAt = session.finishedAt,
    }
    if session.state == "FINISHED" then
        local rows = copy(session.departedResultParticipants or {})
        local byKey = {}
        local function keyOf(row)
            return tostring(row.playerID) .. "|" .. tostring(row.playerName)
        end
        for i, row in ipairs(rows) do byKey[keyOf(row)] = i end
        for _, p in ipairs(participants) do
            local row = {
                playerID = p.playerID, playerName = p.playerName, displayName = p.displayName,
                team = p.team, goals = p.goals, ownGoals = p.ownGoals, touches = p.touches,
                left = false,
            }
            local key = keyOf(row)
            local index = byKey[key]
            if index then rows[index] = row else
                rows[#rows + 1] = row
                byKey[key] = #rows
            end
        end
        payload.resultParticipants = rows
    end

    if session.state == "LOBBY" then
        if session.allReadyAt then
            payload.gridReadySecondsLeft = math.max(0, math.ceil(session.settings.gridReadyTimeout -
                (now - session.allReadyAt)))
        end
        payload.gridTimeoutSecondsLeft = math.max(0, math.ceil(session.settings.gridTimeout -
            (now - session.createdAt)))
    elseif session.state == "COUNTDOWN" and session.countdownEndsAt then
        payload.countdownSecondsLeft = math.max(0, math.ceil(session.countdownEndsAt - now))
    end
    if session.state == "PLAY" then
        if session.matchDeadlineAt then
            payload.matchSecondsLeft = math.max(0, math.ceil(session.matchDeadlineAt - clock))
        end
        if session.kickoffFreezeUntil then
            payload.kickoffFreezeSecondsLeft = math.max(0,
                math.ceil(session.kickoffFreezeUntil - now))
            payload.kickoffFrozen = now < session.kickoffFreezeUntil
        end
        if session.goalPauseUntil then
            payload.goalResetSecondsLeft = math.max(0, math.ceil(session.goalPauseUntil - now))
        end
    end
    return payload
end

---@param session BJFootballSession
pushSessionUpdate = function(session)
    local payload = buildPayload(session)
    session.participants:forEach(function(_, playerID)
        communications_tx.sendToPlayer(playerID, "footballSessionUpdate", payload)
    end)
end

--- The arena, settings and participant rows are unchanged between state/roster events. Avoid
--- serializing and rebroadcasting them every second: football arenas may carry many static props.
---@param session BJFootballSession
pushSessionTick = function(session)
    local now = GetCurrentTime()
    local clock = session.goalPauseStartedAt or now
    local participantStats = {}
    session.participants:forEach(function(p)
        participantStats[#participantStats + 1] = {
            playerID = p.playerID,
            goals = p.goals or 0,
            ownGoals = p.ownGoals or 0,
            touches = p.touches or 0,
        }
    end)
    local payload = {
        id = session.id,
        state = session.state,
        participantCount = session.participants:length(),
        maxParticipants = session.maxParticipants,
        participantStats = participantStats,
        score = { session.score[1] or 0, session.score[2] or 0 },
        scoreLimit = session.settings.scoreLimit,
        ballEpoch = session.ballEpoch or 0,
        ball = copy(session.ball) or false,
        lastTouch = copy(session.lastTouch) or false,
        lastGoal = copy(session.lastGoal) or false,
        resetReason = session.resetReason or false,
        kickoffFrozen = session.state == "PLAY" and session.kickoffFreezeUntil ~= nil and
            now < session.kickoffFreezeUntil or false,
        kickoffFreezeSecondsLeft = session.state == "PLAY" and session.kickoffFreezeUntil and
            math.max(0, math.ceil(session.kickoffFreezeUntil - now)) or 0,
        goalResetSecondsLeft = session.state == "PLAY" and session.goalPauseUntil and
            math.max(0, math.ceil(session.goalPauseUntil - now)) or 0,
        countdownSecondsLeft = session.state == "COUNTDOWN" and session.countdownEndsAt and
            math.max(0, math.ceil(session.countdownEndsAt - now)) or false,
        gridReadySecondsLeft = session.state == "LOBBY" and session.allReadyAt and
            math.max(0, math.ceil(session.settings.gridReadyTimeout - (now - session.allReadyAt))) or false,
        gridTimeoutSecondsLeft = session.state == "LOBBY" and
            math.max(0, math.ceil(session.settings.gridTimeout - (now - session.createdAt))) or false,
        matchSecondsLeft = session.state == "PLAY" and session.matchDeadlineAt and
            math.max(0, math.ceil(session.matchDeadlineAt - clock)) or false,
    }
    session.participants:forEach(function(_, playerID)
        communications_tx.sendToPlayer(playerID, "footballSessionTick", payload)
    end)
end

pushSessionsList = function(target)
    local list = M.sessions:map(summarize):values()
    local availability = buildArenaAvailability()
    communications_tx.sendToPlayer(target or communications_tx.ALL_PLAYERS,
        "footballSessionsList", list, availability)
end

--- 1 Hz tick : resolves the goal reset pause and publishes only changing match state. The full
--- arena/roster snapshot is sent only when that data actually changes.
local function onSlowUpdate()
    if pruneDrainingArenas(GetCurrentTime()) then
        pushSessionsList()
        notifyAvalancheLobbies()
    end
    M.sessions:forEach(function(session)
        if session.state == "COUNTDOWN" then
            pushSessionTick(session)
        elseif session.state == "PLAY" then
            tickMatch(session)
            if M.sessions[session.id] and session.state == "PLAY" then
                pushSessionTick(session)
            end
        elseif session.state == "LOBBY" then
            pushSessionTick(session)
        end
    end)
end

-- Network entry points and service hooks
-- The lobby browser / runner can be opened after the last broadcast (or after a CEF reload).
-- Let a client request fresh state without rebroadcasting to every connected player.
local function footballSessionsRequest(ctxt)
    if not ctxt.sender then return end
    pushSessionsList(ctxt.senderID)
end

local function footballSessionStatusRequest(ctxt)
    if not ctxt.sender then return end
    -- Active session first; a retained FINISHED one only supplies the results snapshot.
    local session = findSessionByParticipant(ctxt.senderID) or
        findFinishedSessionByParticipant(ctxt.senderID)
    if session then
        communications_tx.sendToPlayer(ctxt.senderID, "footballSessionUpdate", buildPayload(session))
    end
end

--- A FINISHED session lingers only for its results screen, and a player who has already moved on to
--- a new lobby is dropped from it, so one player never receives two session payloads at once.
---@param playerID integer
local function leaveFinishedSessions(playerID)
    local retainedSessionChanged = false
    M.sessions:forEach(function(s)
        if s.state ~= "FINISHED" or not s.participants[playerID] then return end
        s.participants[playerID] = nil
        communications_tx.sendToPlayer(playerID, "footballSessionRemoved", s.id)
        if s.participants:length() == 0 then
            return removeSession(s)
        end
        retainedSessionChanged = true
        if s.starterID == playerID then
            s.starterID = s.participants:keys()[1]
        end
    end)
    -- A retained results session still appears in the lobby list; refresh its participant count and
    -- starter after removing the player who moved on to another session.
    if retainedSessionChanged then pushSessionsList() end
end

---@param ctxt BJSContext
---@param arenaId integer?
local function footballStart(ctxt, arenaId, overrides)
    if services_ghostTraffic and services_ghostTraffic.isActive() then
        return services_ghostTraffic.refuse(ctxt)
    end
    if not ctxt.sender then return nil, "noSender" end
    if findSessionByParticipant(ctxt.senderID) then
        communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "You are already in a football session")
        return nil, "alreadyInFootball"
    end
    if services_escortGrid and services_escortGrid.findSessionByParticipant(ctxt.senderID) then
        communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "Leave your Escort session before entering Football")
        return nil, "inEscortSession"
    end
    if services_avalancheGrid and services_avalancheGrid.findSessionByParticipant(ctxt.senderID) then
        communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "Leave your Avalanche session before entering Football")
        return nil, "inAvalancheSession"
    end
    local arena = services_football.getArena(arenaId)
    if not arena or not arena.enabled or not arena.ballModel or not arena.ballSpawn then return end
    local unavailableReason = classifyArenaUnavailableReason(arena)
    if unavailableReason then
        local langKey = REASON_TO_SERVER_LANG[unavailableReason]
        local fallback = REASON_FALLBACK_TEXT[unavailableReason] or REASON_FALLBACK_TEXT.overlap
        communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            localizeServer(ctxt, langKey, fallback))
        return nil, REASON_TO_ERROR_CODE[unavailableReason] or "arenaOverlap"
    end
    local arenaGoals = arena.goals or {}
    if not arenaGoals[1] or not arenaGoals[2] then return end

    local teamSpawns = arena.teamSpawns or {}
    local maxParticipants = #(teamSpawns[1] or {}) + #(teamSpawns[2] or {})
    if maxParticipants < MINIMUM_PARTICIPANTS then return end

    -- A session without a resolved pool cannot hand out a car: every participant would start on
    -- foot while the ball still tries to run. Refuse it up front (a preset deleted after the arena
    -- was saved is the realistic way to get here) instead of silently starting a broken match.
    local settings = buildSettings(arena, overrides)
    if type(settings.vehiclePool) ~= "table" or #settings.vehiclePool == 0 then
        LogWarn(string.format(
            "football: arena %s has no resolvable vehicle preset; refusing to start",
            tostring(arena.id)))
        communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "This football arena needs a valid vehicle preset before it can start")
        return nil, "missingVehiclePreset"
    end

    leaveFinishedSessions(ctxt.senderID)
    ---@type BJFootballSession
    local session = {
        id = UUID(),
        starterID = ctxt.senderID,
        state = "LOBBY",
        createdAt = ctxt.time,
        participants = Table(),
        arena = table.deepcopy(arena),
        settings = settings,
        maxParticipants = maxParticipants,
        score = { 0, 0 },
        ballEpoch = 0,
    }
    addParticipant(session, ctxt.senderID, ctxt.sender.playerName)
    session.ballSpawnerID = pickBallSpawner(session)
    M.sessions[session.id] = session

    utils_async.delayTask(function() onGridTimeout(session.id) end,
        session.settings.gridTimeout, sessionTaskKey(session, "gridTimeout"))

    pushSessionsList()
    notifyAvalancheLobbies()
    pushSessionUpdate(session)
    services_crews.pullIn(ctxt.senderID, "football", session.id)
    return session.id
end

---@param ctxt BJSContext
---@param sessionId string
local function footballJoin(ctxt, sessionId)
    if services_ghostTraffic and services_ghostTraffic.isActive() then
        return services_ghostTraffic.refuse(ctxt)
    end
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or not isJoinable(session) then return end
    if session.participants[ctxt.senderID] then return end
    if findSessionByParticipant(ctxt.senderID) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "You are already in a football session")
    end
    if services_escortGrid and services_escortGrid.findSessionByParticipant(ctxt.senderID) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "Leave your Escort session before entering Football")
    end
    if services_avalancheGrid and services_avalancheGrid.findSessionByParticipant(ctxt.senderID) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "Leave your Avalanche session before entering Football")
    end
    if session.participants:length() >= session.maxParticipants then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "This football session is full")
    end

    leaveFinishedSessions(ctxt.senderID)
    addParticipant(session, ctxt.senderID, ctxt.sender.playerName)
    if not session.ballSpawnerID or not session.participants[session.ballSpawnerID] then
        session.ballSpawnerID = pickBallSpawner(session)
    end
    local participant = session.participants[ctxt.senderID]
    updateReadyState(session)
    if session.state == "PLAY" then
        -- join in progress : the newcomer goes straight onto the smaller side and takes a spawn from
        -- that team's pool, keeping the roster difference at most one
        participant.team = pickBalancedTeam(session)
        participant.leaderboardTeam = participant.team
        if not session.debugSolo and services_footballGoals and services_footballGoals.captureMatchParticipant then
            services_footballGoals.captureMatchParticipant(session.id, participant.playerID, participant.leaderboardTeam)
        end
        participant.ready = true
        assignSpawnForParticipant(session, participant)
    end
    pushSessionsList()
    pushSessionUpdate(session)
end

---@param ctxt BJSContext
---@param sessionId string
local function footballLeave(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or not session.participants[ctxt.senderID] then return end

    if session.state == "PLAY" then
        recordDepartedParticipant(session, session.participants[ctxt.senderID])
    end
    session.participants[ctxt.senderID] = nil
    communications_tx.sendToPlayer(ctxt.senderID, "footballSessionRemoved", sessionId)
    if session.participants:length() == 0 then
        return removeSession(session)
    end
    if session.starterID == ctxt.senderID then
        session.starterID = session.participants:keys()[1]
    end

    if session.state == "COUNTDOWN" then
        if session.participants:length() < MINIMUM_PARTICIPANTS or emptyTeam(session) then
            return removeSession(session)
        end
    elseif session.state == "PLAY" then
        local gone = emptyTeam(session)
        if gone then
            return endMatch(session, gone == 1 and 2 or 1, "teamEmpty")
        end
    elseif session.state == "LOBBY" then
        updateReadyState(session)
    end
    -- a leaving ball owner hands the ball to the deterministic next participant (no epoch bump : the
    -- server never needs to respawn it for the remaining players)
    reassignBallSpawner(session, ctxt.senderID)
    if M.sessions[session.id] then
        pushSessionsList()
        pushSessionUpdate(session)
    end
end

---@param ctxt BJSContext
---@param sessionId string
local function footballCancel(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session then return end
    if session.starterID ~= ctxt.senderID and
        not services_permissions.isStaff(ctxt.sender.playerName) then return end
    removeSession(session)
end

---@param ctxt BJSContext
---@param args string[]
local function chatFootball(ctxt, args)
    local sub = args[1] and args[1]:lower()
    local action = args[2] and args[2]:lower()
    local lang = ctxt.sender.lang
    local function reply(key, color)
        services_chat.directSend(ctxt.senderID, services_lang.get(key, lang), color)
    end

    if sub ~= "debug" or action ~= "start" then
        return reply("chat.command.football.debug.usage", services_chat.COLORS.ERROR)
    end
    if not services_permissions.isStaff(ctxt.sender.playerName) then
        return reply("chat.command.football.debug.staffOnly", services_chat.COLORS.ERROR)
    end
    if findSessionByParticipant(ctxt.senderID) then
        return reply("chat.command.football.debug.alreadyInSession", services_chat.COLORS.ERROR)
    end
    local arenaId = args[3] and tonumber(args[3]) or nil
    if args[3] and not arenaId then
        return reply("chat.command.football.debug.usage", services_chat.COLORS.ERROR)
    end

    local sessionId, failReason = footballStart(ctxt, arenaId)
    local session = sessionId and M.sessions[sessionId]
    if not session then
        if not failReason then
            reply("chat.command.football.debug.startFailed", services_chat.COLORS.ERROR)
        end
        return
    end
    if type(session.settings.vehiclePool) ~= "table" or #session.settings.vehiclePool == 0 then
        removeSession(session)
        return reply("chat.command.football.debug.startFailed", services_chat.COLORS.ERROR)
    end

    -- Solo debug deliberately bypasses the normal two-player ready/lobby flow, but keeps the normal
    -- kickoff countdown, vehicle handout, ball and goal pipeline.
    session.debugSolo = true
    local participant = session.participants[ctxt.senderID]
    if not participant then
        removeSession(session)
        return reply("chat.command.football.debug.startFailed", services_chat.COLORS.ERROR)
    end
    participant.ready = true
    beginCountdown(session)
    reply("chat.command.football.debug.started")
end

---@param ctxt BJSContext
---@param sessionId string
---@param ready boolean
---@param model string?
local function footballReady(ctxt, sessionId, ready, model)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "LOBBY" then return end
    local participant = session.participants[ctxt.senderID]
    if not participant then return end

    participant.ready = ready == true
    if participant.ready and type(model) == "string" and #model > 0 then
        participant.vehicleModel = model
    end
    updateReadyState(session)
    if M.sessions[session.id] and session.state == "LOBBY" then
        pushSessionUpdate(session)
    end
end

---@param playerID integer
local function onPlayerDisconnect(playerID)
    M.sessions:forEach(function(session)
        if not session.participants[playerID] then return end
        if session.state == "PLAY" then
            recordDepartedParticipant(session, session.participants[playerID])
        end
        session.participants[playerID] = nil
        if session.participants:length() == 0 then
            return removeSession(session)
        end
        if session.starterID == playerID then
            session.starterID = session.participants:keys()[1]
        end

        if session.state == "LOBBY" then
            reassignBallSpawner(session, playerID)
            pushSessionsList()
            pushSessionUpdate(session)
        elseif session.state == "COUNTDOWN" then
            if session.participants:length() < MINIMUM_PARTICIPANTS or
                emptyTeam(session) then
                return removeSession(session)
            end
            reassignBallSpawner(session, playerID)
            pushSessionUpdate(session)
        elseif session.state == "PLAY" then
            local gone = emptyTeam(session)
            if gone then
                return endMatch(session, gone == 1 and 2 or 1, "teamEmpty")
            end
            reassignBallSpawner(session, playerID)
            pushSessionUpdate(session)
        end
    end)
end

--- the map changed : an arena snapshot belongs to one map, so every session on it is over
local function onMapChanged()
    M.sessions:forEach(function(session) removeSession(session) end)
    drainingArenas = {}
    pushSessionsList()
    notifyAvalancheLobbies()
end

local function onInit()
    if services_vehicles and services_vehicles.addModeOwnedSpawnPredicate then
        services_vehicles.addModeOwnedSpawnPredicate(isModeOwnedBallSpawn)
    end
    communications_rx.addHandler("footballSessionsRequest", M.footballSessionsRequest)
    communications_rx.addHandler("footballSessionStatusRequest", M.footballSessionStatusRequest)
    communications_rx.addHandler("footballStart", M.footballStart)
    communications_rx.addHandler("footballJoin", M.footballJoin)
    communications_rx.addHandler("footballLeave", M.footballLeave)
    communications_rx.addHandler("footballReady", M.footballReady)
    communications_rx.addHandler("footballBallReady", M.footballBallReady)
    communications_rx.addHandler("footballCancel", M.footballCancel)
    communications_rx.addHandler("footballTouch", M.footballTouch)
    communications_rx.addHandler("footballGoal", M.footballGoal)
    communications_rx.addHandler("footballBallIdentity", M.footballBallIdentity)
    communications_rx.addHandler("footballOutOfBounds", M.footballOutOfBounds)
    services_chatCommands.addCommand("football", "chat.command.football.desc", chatFootball,
        { commandKey = "chat.command.football.command" })
end

M.onInit = onInit
M.onSlowUpdate = onSlowUpdate
M.onPlayerDisconnect = onPlayerDisconnect
M.onMapChanged = onMapChanged

M.conflictsWithArenaBounds = conflictsWithArenaBounds
M.buildArenaAvailability = buildArenaAvailability
M.classifyArenaUnavailableReason = classifyArenaUnavailableReason
M.pushSessionsList = pushSessionsList
M.findSessionByParticipant = findSessionByParticipant
M.buildSettings = buildSettings
M.footballStart = footballStart
M.footballJoin = footballJoin
M.footballLeave = footballLeave
M.footballReady = footballReady
M.footballBallReady = footballBallReady
M.footballCancel = footballCancel
M.footballTouch = footballTouch
M.footballGoal = footballGoal
M.footballBallIdentity = footballBallIdentity
M.footballOutOfBounds = footballOutOfBounds
M.outsideBounds = outsideBounds
M.isModeOwnedBallSpawn = isModeOwnedBallSpawn
M.footballSessionsRequest = footballSessionsRequest
M.footballSessionStatusRequest = footballSessionStatusRequest
M.beginMatch = beginMatch
M.beginCountdown = beginCountdown
M.buildPayload = buildPayload
M.pickBallSpawner = pickBallSpawner

return M
