-- === FILE: BeamJoyClient/lua/ge/extensions/beamjoy/footballRunner.lua ===
--- Live Football client runtime. Receives the session snapshots produced by
--- services/footballGrid.lua and drives the local, gameplay-side half of a match :
---
---   * places the player's car on its team spawn for the kickoff and after every accepted goal
---   * repaints the LOCAL player's own car in their football team colour (team 1 blue / team 2 red,
---     the same pair the football panel uses) once the session is in PLAY, and restores the colours
---     it had before when the match ends, the player leaves, or they switch cars. Remote cars are
---     repainted by their own client and arrive here through BeamMP's paint sync.
---   * freezes the local car while the server reports the kickoff freeze
---   * one designated participant (session.ballSpawnerID) spawns the live ball as a dynamic PROP
---     vehicle through the normal BeamMP client spawn path (core_vehicles.spawnNewVehicle, which
---     BeamMP itself wraps : that is what makes the prop a synchronized remote object for everyone
---     else). On a goal the same networked ball is reset to kickoff and reused; it is deleted when
---     the match ends or this client stops being the owner.
---   * contact detection : the local car's own collision list (map.objects[vid].objectCollisions,
---     the same probe derbyRunner uses for car-to-car contact) is checked for the tracked ball VID,
---     and a debounced footballTouch is reported
---   * goal detection : the synchronized ball object's position is sampled every frame and tested
---     against the arena's goal planes (same lateral/forward/up projection raceRunner uses for race
---     gates), reporting one footballGoal candidate per epoch
---
--- NOT authoritative : the server owns score, teams, clocks and dedupe. This file only produces
--- reports (footballTouch / footballGoal), each carrying the ball's network identity and, for goals,
--- a per-client monotonic sequence.
---
--- Open item this file deliberately instruments : whether a BeamMP-synced PROP object actually shows
--- up in another object's `objectCollisions` table is UNVERIFIED. The contact probe therefore logs
--- (rate limited) every collision id it sees together with its BeamJoy type ("Prop"/"Car"/...) and
--- whether it is the tracked ball, so a live test can answer that question from the log alone.

-- how often the contact probe may report a touch for this client
local TOUCH_REPORT_INTERVAL_MS = 400
-- rate limit for the diagnostic contact log
local CONTACT_LOG_INTERVAL_MS = 2000
-- rate limit for "objectCollisions is empty/absent" diagnostics
local NO_COLLISION_LOG_INTERVAL_MS = 10000
-- how long the PLAY-entry teleport keeps retrying while the player has no car
local TELEPORT_RETRY_LIMIT_MS = 15000
-- how often the ball owner retries a failed spawn
local BALL_SPAWN_RETRY_MS = 2000
-- A permanent refusal (MaxCars, a model the server cannot accept, ...) must not turn into the
-- original endless 2 s loop. Five attempts with a growing pause is enough to ride out a transient
-- rejection while surfacing a clear error for a permanent one.
local BALL_SPAWN_MAX_ATTEMPTS = 5
local BALL_SPAWN_BACKOFF_MS = 3000
local BALL_GROUND_CLEARANCE = 0.04
local BALL_FALLBACK_RADIUS = 0.3
-- the key half of the reported ball identity ; the VID is the cross-client network id
local BALL_KEY = "football"
-- Wait this long for a crossing that happened before the sound network identity was available.
-- A goal candidate is only flushed when the same local object still represents the same session,
-- owner and epoch; otherwise it is dropped. The window is intentionally shorter than a match pause.
local GOAL_PENDING_TIMEOUT_MS = 1500
-- Give a pending goal candidate a short head start over the owner's out-of-bounds report.
local GOAL_PENDING_OOB_GRACE_MS = 500
-- Vehicle handout: replace-first, but wait for BeamMP to know the old local object before spawning
-- the replacement. This keeps cap=1 from rejecting the preset car. The wait is bounded.
local HANDOUT_DELETE_TIMEOUT_MS = 3000
local HANDOUT_DELETE_POLL_MS = 100
local HANDOUT_MAX_ATTEMPTS = 3
local HANDOUT_RETRY_DELAY_MS = 1500
local HANDOUT_LATE_REJECT_MS = 5000

-- Team colours : the same blue/red pair the football panel (windows/main/football/app.html) labels
-- team 1 and team 2 with (#42a5f5 / #ef5350) and the arena editor draws team spawns/goals in.
-- Plain rgb tables rather than BJColor : this file never calls BJColor() at load time.
local TEAM_COLORS = {
    [1] = { r = 0x42 / 255, g = 0xa5 / 255, b = 0xf5 / 255 },
    [2] = { r = 0xef / 255, g = 0x53 / 255, b = 0x50 / 255 },
}
local GOAL_TEAM_SHAPES = {
    [1] = "/art/shapes/beamjoy/footballGoalBlue.dae",
    [2] = "/art/shapes/beamjoy/footballGoalRed.dae",
}
local GOAL_MATERIALS_FILE = "/art/shapes/beamjoy/football_goal.materials.json"
local GOAL_MATERIALS_LOADED = false
local GOAL_MATERIALS_ATTEMPTED = false
local function blockMatchCameras()
    camera.blockCameras(camera.CAMERAS.BIG_MAP, camera.CAMERAS.FREE,
        camera.CAMERAS.CINEMATIC, camera.CAMERAS.STEADYCAM)
end

local M = {
    dependencies = { "beamjoy_communications", "beamjoy_vehicles", "beamjoy_vehiclePresets", "beamjoy_props",
        "beamjoy_football", "beamjoy_lang", "beamjoy_inputs", "beamjoy_ui_activityEditor", "camera", "async" },

    ---@type table? last footballSessionUpdate payload
    session = nil,
    ---@type integer? local game VID of the ball object this client knows about
    ballLocalVid = nil,
    ---@type boolean this client created the current ball; remote replicas must never be deleted here
    ballOwnedLocally = false,
    ---@type boolean the reused ball is frozen at the kickoff spot during the goal reset pause
    ballResetFrozen = false,
    ---@type integer? cross-client network id of the ball (BeamMP remoteVehID)
    ballRemoteVID = nil,
    ---@type integer? session.ballEpoch the current local ball was spawned for (owner side)
    spawnedEpoch = nil,
    ---@type string? session id the local ball belongs to
    ballSessionId = nil,
    ---@type string? arena ball model the local ball belongs to
    ballModel = nil,
    ---@type table[] every game-owned ball object THIS client created for the current match
    --- (used by lifecycle cleanup; can contain more than one after a past duplicate bug)
    matchBallObjects = {},
    ---@type integer monotonically increasing key for matchBallObjects entries
    matchBallSeq = 0,
    ---@type string? cache key (session + epoch + owner) the non-owner lookup was made for
    ballLookupKey = nil,
    ---@type table? pending goal crossing waiting for a stable network identity
    pendingGoal = nil,
    ---@type string? session|owner|epoch budget key for ball spawn attempts
    ballSpawnBudgetKey = nil,
    ---@type integer confirmed/rejected ball spawn attempts for the current budget key
    ballSpawnAttempts = 0,
    ---@type integer? GetCurrentTimeMillis before which the next ball spawn is not attempted
    ballSpawnNextAtMs = nil,
    ---@type boolean permanent ball-spawn message already shown for this budget key
    ballSpawnFailureNotified = false,
    ---@type vec3? ball position of the previous frame, goal crossing sweep
    lastBallPos = nil,
    ---@type integer? suppress false contact/goal reports while the networked ball settles after reset
    ballInteractionGuardUntilMs = nil,
    ---@type number? ball width used as goal leniency (metres)
    ballWidth = nil,
    ---@type number? ball height used as goal leniency (metres)
    ballHeight = nil,
    ---@type integer per-client goal report sequence, monotonic for the session
    goalSeq = 0,
    ---@type integer? epoch this client already reported a goal for
    goalReportedEpoch = nil,
    oobReportEpoch = nil,
    oobReportAtMs = nil,
    identityReportEpoch = nil,
    identityReportAtMs = nil,
    ---@type integer? GetCurrentTimeMillis of the last footballTouch sent
    lastTouchSentMs = nil,
    ---@type integer? GetCurrentTimeMillis of the last contact diagnostic log
    lastContactLogMs = nil,
    ---@type integer? GetCurrentTimeMillis of the last "no collision data" log
    lastNoCollisionLogMs = nil,
    ---@type integer? GetCurrentTimeMillis of the last ball spawn attempt
    lastBallSpawnAttemptMs = nil,
    playerCarVid = nil,
    ---@type integer? last preset car this runner issued, kept across sessions so a countdown can
    ---replace it instead of leaving an orphan in the player's BeamMP vehicle list
    modeVehicleVid = nil,
    ---@type NGVehicle? exact object tracked by modeVehicleVid (a reused VID must not be deleted)
    modeVehicleObject = nil,
    preparedSessionId = nil,
    ---@type boolean a vehicle handout is currently waiting for delete/spawn
    handoutPending = false,
    ---@type integer handout attempts for the current session
    handoutAttempts = 0,
    ---@type integer? GetCurrentTimeMillis before which no retry is made
    handoutNextAttemptMs = nil,
    ---@type integer? GetCurrentTimeMillis when the last handout succeeded
    handoutIssuedAtMs = nil,
    ---@type boolean the current session's handout is permanently failed
    handoutFailed = false,
    ---@type boolean permanent-failure message already shown for this session
    handoutFailureNotified = false,
    ---@type boolean spawn-queue/camera/window setup already done for preparedSessionId
    countdownPrepared = false,
    spawnQueueForced = false,
    previousSpawnQueueSetting = nil,
    ---@type integer? GetCurrentTimeMillis of the last registry scan for the ball
    lastBallLookupMs = nil,

    -- Team-spawn placement, once per ball epoch (kickoff and every accepted goal)
    ---@type boolean waiting for a car to teleport
    teleportPending = false,
    ---@type integer? GetCurrentTimeMillis after which the teleport is given up
    teleportDeadlineMs = nil,
    ---@type integer? epoch currently waiting for a car to place
    teleportEpoch = nil,
    ---@type integer? last epoch for which this client's car was placed
    placedEpoch = nil,
    ---@type string? session id the teleport was performed for
    playSessionId = nil,
    ---@type boolean last freeze state written to the local car
    kickoffFrozen = false,
    ---@type integer? vid currently frozen by this runner
    frozenVid = nil,
    ---@type integer? locally ghosted participant car (never the ball)
    ghostVid = nil,
    ghostActive = false,
    previousCamera = nil,
    respawnLockedUntilMs = nil,
    respawnVid = nil,
    lastRespawnSeconds = nil,
    ignoreResetVid = nil,
    ignoreResetUntilMs = nil,
    goalTeleportVid = nil,
    goalTeleportEpoch = nil,
    goalTeleportUntilMs = nil,
    placingTeamSpawn = false,

    -- set only while spawnBallVehicle temporarily relaxes BeamJoy's prop-spawn permission gate
    ---@type boolean
    spawningBall = false,

    -- team colour repaint of the LOCAL player's own car (remote cars are repainted by their own
    -- client and reach everybody else through BeamMP's paint sync)
    ---@type {x:number, y:number, z:number, w:number}[]? original colours of paintedVid, 3 slots
    originalPaints = nil,
    ---@type integer? vid whose paint this client overrode for the current team colour
    paintedVid = nil,
    ---@type integer? team colour currently applied to paintedVid
    paintedTeam = nil,
}

---@return table? participant row of this client in the current session
local function selfParticipant()
    local session = M.session
    if not session or type(session.participants) ~= "table" then return nil end
    local selfName = MPConfig.getNickname()
    return table.find(session.participants, function(p) return p.playerName == selfName end)
end

local function pushHud(session)
    if not session then
        return beamjoy_communications_ui.send("BJFootballHud", { active = false })
    end
    local participant = selfParticipant()
    if not participant then
        return beamjoy_communications_ui.send("BJFootballHud", { active = false })
    end
    local readyCount = 0
    for _, p in ipairs(session.participants or {}) do
        if p.ready then readyCount = readyCount + 1 end
    end
    local score = session.score or {}
    beamjoy_communications_ui.send("BJFootballHud", {
        active = true,
        sessionId = session.id,
        state = session.state,
        arenaName = session.arenaName or (session.arena and session.arena.name),
        team = participant.team,
        score = { score[1] or 0, score[2] or 0 },
        scoreLimit = session.scoreLimit or (session.settings and session.settings.scoreLimit),
        matchSecondsLeft = session.matchSecondsLeft,
        countdownSecondsLeft = session.countdownSecondsLeft,
        goalResetSecondsLeft = session.goalResetSecondsLeft,
        resetReason = session.resetReason,
        kickoffFreezeSecondsLeft = session.kickoffFreezeSecondsLeft,
        respawnSecondsLeft = M.respawnLockedUntilMs and
            math.max(0, math.ceil((M.respawnLockedUntilMs - GetCurrentTimeMillis()) / 1000)) or 0,
        gridReadySecondsLeft = session.gridReadySecondsLeft,
        participantCount = session.participantCount or #(session.participants or {}),
        readyCount = readyCount,
        lastGoal = session.lastGoal,
        winner = session.winner,
        winReason = session.winReason,
    })
end

local function ballInteractionGuarded()
    if not M.ballInteractionGuardUntilMs then return false end
    if GetCurrentTimeMillis() < M.ballInteractionGuardUntilMs then return true end
    M.ballInteractionGuardUntilMs = nil
    return false
end

---@param session table
---@return string? ballModel
local function ballModelOf(session)
    local arena = session and session.arena
    return arena and arena.ballModel or nil
end

---@param session table
---@return {pos:{x:number,y:number,z:number}, dir:{x:number,y:number,z:number}}?
local function ballSpawnOf(session)
    local arena = session and session.arena
    return arena and arena.ballSpawn or nil
end

--- Treat the saved ball spawn point as the ground contact point, then lift the ball by its radius.
---@param session table
---@param vid integer?
---@return vec3?
local function ballGroundPosition(session, vid)
    local spawn = ballSpawnOf(session)
    if not spawn or not spawn.pos then return nil end

    local height = tonumber(M.ballHeight)
    if (not height or height <= 0) and vid then
        local obj = be:getObjectByID(vid)
        if obj then
            local ok, measured = pcall(function() return obj:getInitialHeight() end)
            height = ok and tonumber(measured) or nil
            if height and height > 0 then M.ballHeight = height end
        end
    end
    local radius = height and height > 0 and height / 2 or BALL_FALLBACK_RADIUS
    return vec3(spawn.pos.x, spawn.pos.y, spawn.pos.z + radius + BALL_GROUND_CLEARANCE)
end

---@param session table
---@return integer
local function ballEpochOf(session)
    return tonumber(session.ballEpoch) or 0
end

---@return boolean
local function isPlayActive()
    return M.session ~= nil and M.session.state == "PLAY"
end

---@return boolean
local function isBallOwner(session)
    local participant = selfParticipant()
    return participant ~= nil and session.ballSpawnerID == participant.playerID
end

--- BE object handle of a VID, nil when the object is gone (also covers the "not synced yet" case).
---@param vid integer?
---@return NGVehicle?
local function objectByID(vid)
    if not vid then return nil end
    return be:getObjectByID(vid)
end

---@param p Point4F?
---@return {x: number, y: number, z: number, w: number}?
local function snapshotColorField(p)
    if not p then return nil end
    return { x = p.x, y = p.y, z = p.z, w = p.w }
end

--- NGPaint at the flat material defaults the vehicle colour API expects (field names as the game's
--- own validateVehiclePaint reads them). Used for the team override and for the restore, so both go
--- through the exact same liveUpdateVehicleColors path.
---@param r number
---@param g number
---@param b number
---@param a number?
---@return NGPaint
local function ngPaint(r, g, b, a)
    return {
        baseColor = { r, g, b, a or 1 },
        metallic = .5,
        roughness = .5,
        clearcoat = .5,
        clearcoatRoughness = .5,
    }
end

--- Paints every paint slot of one vehicle through beamjoy_vehicles.paint (which calls
--- extensions.core_vehicle_manager.liveUpdateVehicleColors, the mechanism BeamMP already syncs to
--- every other client). Contained : a model without paintable slots, or a vehicle that is not fully
--- loaded, must never take the runner down.
---@param veh NGVehicle
---@param paint NGPaint
---@return boolean
local function paintVehicle(veh, paint)
    local ok, err = pcall(beamjoy_vehicles.paint, veh, { [1] = paint, [2] = paint, [3] = paint })
    if not ok then
        LogWarn(string.format("beamjoy_football: repaint failed (vid=%s) : %s",
            tostring(veh:getID()), tostring(err)))
        return false
    end
    return true
end

--- Hands the local player's car back the colours it had before this runner painted it. A no-op when
--- nothing was ever overridden, when the car has since been deleted (respawn / leave : the object
--- lookup simply misses) and when called twice. The snapshot is dropped either way, so a replaced
--- car is never restored to the previous car's colours.
local function restoreTeamColor()
    local vid = M.paintedVid
    local snapshot = M.originalPaints
    M.paintedVid = nil
    M.paintedTeam = nil
    M.originalPaints = nil
    if not vid or not snapshot then return end

    local obj = objectByID(vid)
    if not obj then return end
    local paintData = {}
    for slot = 1, 3 do
        local snap = snapshot[slot]
        if snap then paintData[slot] = ngPaint(snap.x, snap.y, snap.z, snap.w) end
    end
    if next(paintData) == nil then return end

    local ok, err = pcall(beamjoy_vehicles.paint, obj, paintData)
    if not ok then
        LogWarn(string.format("beamjoy_football: paint restore failed (vid=%s) : %s",
            tostring(vid), tostring(err)))
    else
        LogInfo(string.format("beamjoy_football: original paint restored (vid=%s)", tostring(vid)))
    end
end

--- Paints the LOCAL player's own car in the colour of their football team. Called every frame while
--- the session is in PLAY, but only actually paints when the car or the assigned team changed : one
--- paint call is a live colour update / network sync, not something to redo every frame. Only this
--- client's own current vehicle is ever touched ; every other player's client repaints its own car
--- the same way, so no cross-client or global override is involved.
---@param participant table? this client's participant row
local function applyTeamColor(participant)
    local team = tonumber(participant and participant.team)
    local color = team and TEAM_COLORS[team]
    if not color then return end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh then return end
    if not M.playerCarVid or own.vid ~= M.playerCarVid then
        if M.paintedVid then restoreTeamColor() end
        return
    end

    -- switched / respawned into another car : the old one gets its colours back (a no-op when it is
    -- already gone), the new one is snapshotted below
    if M.paintedVid and M.paintedVid ~= own.vid then restoreTeamColor() end
    if M.paintedVid == own.vid and M.paintedTeam == team then return end

    if not M.originalPaints then
        -- the car's real, currently rendered colours ; getFullConfig(veh).paints stays empty for a
        -- car that just uses its own .pc colours, which would make the restore a no-op later (same
        -- source and reasoning as infectedRunner's own role-colour override)
        M.originalPaints = {
            snapshotColorField(own.veh.color),
            snapshotColorField(own.veh.colorPalette0),
            snapshotColorField(own.veh.colorPalette1),
        }
        M.paintedVid = own.vid
    end
    M.paintedTeam = team
    if not paintVehicle(own.veh, ngPaint(color.r, color.g, color.b, 1)) then
        -- do not stamp a team colour that never actually landed : the next frame retries
        M.paintedTeam = nil
        return
    end
    LogInfo(string.format("beamjoy_football: team %d colour applied (vid=%s)",
        team, tostring(own.vid)))
end

--- BeamMP only frees the server's copy of a vehicle when the local object is deleted AFTER the
--- spawn echo gave it a serverVehicleString. Deleting a just-created vehicle earlier never sends
--- that delete, so the slot stays occupied on the server forever; after MaxCars such leaked slots
--- make BeamMP reject (and instantly delete) every later spawn, including the preset car and the
--- ball. Anything that can delete a freshly spawned vehicle therefore waits for its registration.
--- The wait is bound to the exact object, not just its VID: the game may reuse a VID for a new
--- local object while a delayed task is still queued.
---@param veh NGVehicle? object captured when the delete was requested
---@param vid integer
---@param purpose string
---@param deadlineMs integer?
---@param onDone fun(deleted:boolean, reason:string?)? called once when the attempt is finished
local function deleteWhenRegistered(veh, vid, purpose, deadlineMs, onDone)
    local function finish(deleted, reason)
        if onDone then onDone(deleted == true, reason) end
    end
    local current = be:getObjectByID(vid)
    if not current then return finish(true, "already gone") end
    if veh and current ~= veh then
        -- A new object reused the VID. Never delete it on behalf of the old one.
        LogWarn(string.format(
            "beamjoy_football: delayed delete abandoned for %s (vid=%s was reused by a new object)",
            purpose, tostring(vid)))
        return finish(false, "vid reused")
    end
    local entry = beamjoy_vehicles.getVehicle(vid, true)
    -- serverVID ("ownerID-vehicleID") is only known once BeamMP's spawn echo arrived. remoteVID
    -- falls back to the local vid for a local car, so it cannot be used for this test.
    -- Never delete a remote car if a stale vid ever resolved to one.
    if entry and entry.isLocal == false then return finish(false, "remote object") end
    if entry and entry.serverVID then
        local ok, err = pcall(function() current:delete() end)
        if not ok then
            LogError(string.format("beamjoy_football: vehicle delete failed (vid=%s, %s) : %s",
                tostring(vid), purpose, tostring(err)))
            return finish(false, "delete failed")
        end
        return finish(true)
    end

    local deadline = deadlineMs or (GetCurrentTimeMillis() + HANDOUT_DELETE_TIMEOUT_MS)
    if GetCurrentTimeMillis() >= deadline then
        -- Never keep a broken object forever; this is the last resort after the echo had its time.
        -- This does not pretend the server slot was freed when BeamMP never registered the object.
        LogWarn(string.format(
            "beamjoy_football: vehicle %s was never registered by BeamMP, deleting it anyway (%s)",
            tostring(vid), purpose))
        local ok = pcall(function() current:delete() end)
        return finish(ok, ok and "deadline" or "delete failed")
    end
    -- One task per exact object, so a queued delete for an old object can never replace/cancel the
    -- delete of a new object that happens to reuse the same numeric VID.
    async.delayTask(function()
        deleteWhenRegistered(veh or current, vid, purpose, deadline, onDone)
    end, HANDOUT_DELETE_POLL_MS, "footballSafeDelete-" .. tostring(vid) .. "-" .. tostring(veh or current))
end

--- Every ball object THIS client created for a match. `ballLocalVid` is only the currently
--- active one; a past duplicate bug could leave older objects behind after that pointer moved.
--- Cleanup must target this registry, not just the active VID.
---@param session table
---@param veh NGVehicle
---@param vid integer
---@param model string?
---@return table? entry
local function trackMatchBall(session, veh, vid, model)
    if not session or not veh or not vid then return nil end
    M.matchBallSeq = (M.matchBallSeq or 0) + 1
    local entry = {
        key = M.matchBallSeq,
        sessionId = session.id,
        ownerID = session.ballSpawnerID,
        epoch = ballEpochOf(session),
        vid = vid,
        object = veh,
        model = model,
        at = GetCurrentTimeMillis(),
    }
    M.matchBallObjects[#M.matchBallObjects + 1] = entry
    return entry
end

--- Deletes every tracked ball object belonging to `sessionId`, or every tracked match ball when
--- sessionId is nil. The exact object reference is required: a reused VID or an unrelated prop is
--- never deleted. deleteWhenRegistered already has the bounded serverVID wait per object.
---@param reason string
---@param sessionId string?
local function cleanupMatchBalls(reason, sessionId)
    if type(M.matchBallObjects) ~= "table" or #M.matchBallObjects == 0 then return end
    local remaining = {}
    for _, entry in ipairs(M.matchBallObjects) do
        if sessionId and entry.sessionId ~= sessionId then
            remaining[#remaining + 1] = entry
        else
            local current = entry.vid and objectByID(entry.vid)
            if not current then
                -- Already gone (including a server-side reject): nothing left to delete.
            elseif current ~= entry.object then
                LogWarn(string.format(
                    "beamjoy_football: match ball cleanup skipped vid=%s (%s): object was replaced",
                    tostring(entry.vid), tostring(reason)))
            elseif entry.model and current.jbeam ~= entry.model then
                LogWarn(string.format(
                    "beamjoy_football: match ball cleanup skipped vid=%s (%s): model changed",
                    tostring(entry.vid), tostring(reason)))
            else
                LogInfo(string.format("beamjoy_football: match ball removal requested (vid=%s, %s)",
                    tostring(entry.vid), tostring(reason)))
                deleteWhenRegistered(current, entry.vid, "match ball " .. tostring(reason),
                    GetCurrentTimeMillis() + HANDOUT_DELETE_TIMEOUT_MS)
            end
        end
    end
    M.matchBallObjects = remaining
end

--- Deletes the ball prop(s) this client created for the current match. The active pointer is only
--- a legacy fallback for an object created before the registry learned about it.
---@param reason string
---@param sessionId string?
local function destroyBall(reason, sessionId)
    local targetSession = sessionId or M.ballSessionId or (M.session and M.session.id)
    local activeVid = M.ballLocalVid
    local activeTracked = false
    for _, entry in ipairs(M.matchBallObjects or {}) do
        if entry.vid == activeVid and (not targetSession or entry.sessionId == targetSession) then
            activeTracked = true
            break
        end
    end
    cleanupMatchBalls(reason, targetSession)
    if activeVid and M.ballOwnedLocally and not activeTracked and
        (not targetSession or not M.ballSessionId or M.ballSessionId == targetSession) then
        local veh = be:getObjectByID(activeVid)
        if M.ballResetFrozen then beamjoy_vehicles.setFreeze(activeVid, false) end
        if veh then
            LogInfo(string.format("beamjoy_football: ball removal requested (vid=%s, reason=%s)",
                tostring(activeVid), tostring(reason)))
            deleteWhenRegistered(veh, activeVid, "ball " .. tostring(reason),
                GetCurrentTimeMillis() + HANDOUT_DELETE_TIMEOUT_MS)
        end
    end
    M.ballLocalVid = nil
    M.ballOwnedLocally = false
    M.ballResetFrozen = false
    M.ballRemoteVID = nil
    M.spawnedEpoch = nil
    M.ballSessionId = nil
    M.ballModel = nil
    M.ballLookupKey = nil
    M.pendingGoal = nil
    M.lastBallPos = nil
    M.ballWidth = nil
    M.ballHeight = nil
end

--- Spawns the arena's ball as a dynamic PROP through core_vehicles.spawnNewVehicle : BeamMP's own
--- multiplayer layer wraps that function, so the prop becomes a normal synchronized remote vehicle
--- (VID/network identity included). BeamJoy's own vehicle-spawn policy (vehicles.lua's
--- onBJRequestCanSpawnVehicle) otherwise denies PROP models to players without the SpawnProps
--- permission, which must not apply to a game-owned ball : that one handler is relaxed for exactly
--- this synchronous spawn call and restored immediately afterwards, so an unrelated spawn made in
--- the same frame is unaffected.
---@param model string
---@param opt table
---@return NGVehicle? veh
local function spawnBallVehicle(model, opt)
    local previousHandler = beamjoy_vehicles.onBJRequestCanSpawnVehicle
    M.spawningBall = true
    if previousHandler then
        beamjoy_vehicles.onBJRequestCanSpawnVehicle = function(req, m, c, action)
            if M.spawningBall and m == model then
                req.state = true
                return
            end
            return previousHandler(req, m, c, action)
        end
    end
    local ok, veh = pcall(core_vehicles.spawnNewVehicle, model, opt)
    if previousHandler then beamjoy_vehicles.onBJRequestCanSpawnVehicle = previousHandler end
    M.spawningBall = false
    if ok and veh then return veh end

    LogWarn(string.format("beamjoy_football: ball spawn via core_vehicles failed (%s)",
        tostring(veh)))
    -- last resort : vehicleSelector's captured pre-wrapper function (still BeamMP's wrapper when
    -- BeamMP patched core_vehicles before vehicleSelector loaded). Only used when the normal path
    -- refused the spawn outright.
    local selector = extensions and extensions.vehicleSelector
    local baseSpawn = selector and selector.baseFunctions and selector.baseFunctions.core_vehicles and
        selector.baseFunctions.core_vehicles.spawnNewVehicle
    if baseSpawn then
        local okBase, baseVeh = pcall(baseSpawn, model, opt)
        if okBase and baseVeh then return baseVeh end
        LogWarn(string.format("beamjoy_football: ball spawn via vehicleSelector base failed (%s)",
            tostring(baseVeh)))
    end
end

--- Reuse the networked ball between goals instead of deleting and respawning it. One object keeps
--- its BeamMP identity and avoids a vehicle create/delete burst on every score.
---@param session table
---@param epoch integer
---@param freeze boolean
---@return boolean
local function resetOwnedBallForEpoch(session, epoch, freeze)
    if not M.ballOwnedLocally or not M.ballLocalVid then return false end
    local veh = objectByID(M.ballLocalVid)
    local spawn = ballSpawnOf(session)
    if not veh or not spawn or not spawn.pos then return false end

    local pos = ballGroundPosition(session, M.ballLocalVid)
    if not pos then return false end
    local dir = spawn.dir and vec3(spawn.dir.x, spawn.dir.y, spawn.dir.z) or nil
    local ok, err = pcall(function()
        beamjoy_vehicles.setVehiclePositionRotation(veh, pos, dir, vec3(0, 0, 1), {
            cling = false,
            safe = false,
        })
        if veh.applyClusterVelocityScaleAdd then
            veh:applyClusterVelocityScaleAdd(veh:getRefNodeId(), 0, 0, 0, 0)
        end
    end)
    if not ok then
        LogWarn(string.format("beamjoy_football: ball reset failed (epoch=%s) : %s",
            tostring(epoch), tostring(err)))
        return false
    end

    beamjoy_vehicles.setFreeze(M.ballLocalVid, freeze)
    M.ballResetFrozen = freeze == true
    M.spawnedEpoch = epoch
    M.ballSessionId = session.id
    M.ballModel = ballModelOf(session)
    M.pendingGoal = nil
    M.lastBallPos = nil
    M.ballInteractionGuardUntilMs = GetCurrentTimeMillis() + 750
    M.ballWidth, M.ballHeight = nil, nil
    M.lastBallSpawnAttemptMs = nil
    LogInfo(string.format("beamjoy_football: reused ball at kickoff (epoch=%s vid=%s frozen=%s)",
        tostring(epoch), tostring(M.ballLocalVid), tostring(M.ballResetFrozen)))
    return true
end

--- Keep vehicle creation on the activity's normal COUNTDOWN transition, as Derby/Infected do.
--- During PLAY this helper only returns control to that same match vehicle if the ball took focus.
local function ensurePlayerVehicle(session)
    local own = beamjoy_vehicles.getCurrentOwn()
    local isBall = own and (own.vid == M.ballLocalVid or own.jbeam == (session.arena or {}).ballModel or
        own.type == "Prop")
    if own and own.veh and own.veh.jbeam ~= beamjoy_vehicles.WALKING and not isBall then
        M.playerCarVid = own.vid
        return true
    end
    local car = M.playerCarVid and be:getObjectByID(M.playerCarVid)
    if car then be:enterVehicle(0, car) end
    return false
end

local function flushSpawnQueue()
    pcall(function() MPVehicleGE.applyQueuedEvents() end)
end

--- Captures what is needed to put the player back in a car if a preset spawn fails after the old
--- car was already removed. The preset pool/entry/spawn point are validated BEFORE any deletion, so
--- this is only the spawnNewVehicle failure case.
---@param own BJVehicle?
---@return table? restore { model, config, pos, rot }
local function captureRestoreVehicle(own)
    if not own or not own.veh then return nil end
    local identity = beamjoy_vehicles.getCurrentConfigIdentity(own.veh)
    if not identity or not identity.model then return nil end
    local pos, rot = beamjoy_vehicles.getVehiclePositionRotation(own.veh)
    if not pos then return nil end
    return {
        model = identity.model,
        config = identity.config,
        pos = vec3(pos.x, pos.y, pos.z),
        rot = rot,
    }
end

--- Deletes every car this runner previously handed out for a match, whether the player is still in
--- it or left it parked. A preset car that nobody deletes stays in the player's BeamMP vehicle list
--- forever; enough of them reach MaxCars/MaxCars-equivalent caps, after which BeamMP rejects and
--- instantly deletes every new spawn (the preset car never appears and the ball respawns forever).
--- The server counts a replacement against the player's cap only between the spawn and the delete,
--- so the old car has to be gone before the new one is requested : the reason the handout replaces
--- first and spawns second, exactly like Escort's forceRandomPoolVehicle.
--- Deletion waits for BeamMP's spawn echo (serverVID) of the exact old object, otherwise BeamMP
--- never sends `Od` and the old slot still counts against cap=1 when the replacement arrives.
---@param session table
---@param previousOwn BJVehicle?
---@param onDone fun()
local function releaseModeVehicles(session, previousOwn, onDone)
    local seen, targets = {}, {}
    local function add(vid, expected)
        if not vid or seen[vid] then return end
        if not expected and vid == M.modeVehicleVid then
            -- No object identity for this legacy VID: never risk deleting a reused local object.
            return
        end
        local current = be:getObjectByID(vid)
        if not current then return end
        if expected and current ~= expected then
            LogWarn(string.format(
                "beamjoy_football: old match vehicle %s changed object; leaving the new one alone",
                tostring(vid)))
            return
        end
        if session and session.arena and current.jbeam == session.arena.ballModel then return end
        seen[vid] = true
        if M.frozenVid == vid then M.frozenVid = nil end
        targets[#targets + 1] = { vid = vid, veh = current }
    end
    add(M.modeVehicleVid, M.modeVehicleObject)
    if previousOwn then add(previousOwn.vid, previousOwn.veh) end
    if #targets == 0 then return onDone() end

    local remaining = #targets
    local finished = false
    local function complete()
        if finished then return end
        remaining = remaining - 1
        if remaining > 0 then return end
        finished = true
        onDone()
    end
    for _, target in ipairs(targets) do
        deleteWhenRegistered(target.veh, target.vid, "old match vehicle",
            GetCurrentTimeMillis() + HANDOUT_DELETE_TIMEOUT_MS, function(deleted, reason)
                if not deleted then
                    LogWarn(string.format(
                        "beamjoy_football: old match vehicle cleanup incomplete (vid=%s, %s)",
                        tostring(target.vid), tostring(reason)))
                end
                complete()
            end)
    end
end

---@param session table
---@param participant table
---@param previousOwn BJVehicle?
---@param restore table?
---@param onDone fun(ok:boolean, permanent:boolean?)
local function spawnCountdownVehicle(session, participant, previousOwn, restore, onDone)
    local pool = session.settings and session.settings.vehiclePool
    if type(pool) ~= "table" or #pool == 0 then
        LogWarn("beamjoy_football: session has no resolved vehicle preset pool")
        return onDone(false, true)
    end
    local installed = beamjoy_vehicles.getAllVehicleConfigs(nil, { trailers = true, props = true })
    local available = table.filter(pool, function(entry) return installed[entry.model] ~= nil end)
    if #available == 0 then
        LogWarn("beamjoy_football: none of the preset vehicles are installed locally")
        return onDone(false, true)
    end
    local entry = available[math.random(#available)]
    local spawn = participant and participant.spawnPos
    if not spawn then
        LogWarn("beamjoy_football: participant has no assigned team spawn")
        return onDone(false, false)
    end
    local pos = vec3(spawn.x, spawn.y, spawn.z)
    local opt = { pos = pos }
    if entry.config then opt.config = entry.config end
    if participant.spawnDir then
        local dir = vec3(participant.spawnDir.x, participant.spawnDir.y, participant.spawnDir.z)
        if dir:length() > 1e-4 then opt.rot = quatFromDir(dir:normalized(), vec3(0, 0, 1)) end
    end

    -- The player's cap is checked by the server at spawn time : remove the old car (and any preset
    -- car left over from an earlier match) first, otherwise a cap of 1 rejects this spawn and
    -- BeamMP deletes the preset car instantly. The callback fires only after the exact old object
    -- is gone (or the bounded wait gives up), never on a bare async timer.
    releaseModeVehicles(session, previousOwn, function()
        if M.session ~= session then return onDone(false, false) end
        local ok, veh = pcall(core_vehicles.spawnNewVehicle, entry.model, opt)
        if not ok or not veh then
            LogWarn(string.format("beamjoy_football: preset vehicle spawn failed (%s)", tostring(veh)))
            if restore then
                local optRestore = { pos = restore.pos }
                if restore.config then optRestore.config = restore.config end
                if restore.rot then optRestore.rot = restore.rot end
                local okRestore, vehRestore = pcall(core_vehicles.spawnNewVehicle, restore.model, optRestore)
                if okRestore and vehRestore then
                    be:enterVehicle(0, vehRestore)
                    M.playerCarVid = vehRestore:getID()
                    LogInfo(string.format("beamjoy_football: previous car restored after failed handout (%s)",
                        tostring(restore.model)))
                else
                    LogError("beamjoy_football: player left without a car after a failed handout")
                end
            end
            return onDone(false, false)
        end
        be:enterVehicle(0, veh)
        M.playerCarVid = veh:getID()
        M.modeVehicleVid = veh:getID()
        M.modeVehicleObject = veh
        if camera.getCamera() == camera.CAMERAS.FREE then camera.toggleFreeCam() end
        beamjoy_vehicles.setVehiclePositionRotation(veh, pos,
            participant.spawnDir and vec3(participant.spawnDir.x, participant.spawnDir.y, participant.spawnDir.z) or nil,
            vec3(0, 0, 1), { cling = false })
        LogInfo(string.format("beamjoy_football: countdown issued preset vehicle=%s vid=%s team=%s",
            tostring(entry.model), tostring(veh:getID()), tostring(participant.team)))
        onDone(true)
    end)
end

local function ensureGoalMaterials()
    if GOAL_MATERIALS_LOADED then return true end

    local hasBlue = scenetree.findObject("bjFootballGoalBlue") ~= nil
    local hasRed = scenetree.findObject("bjFootballGoalRed") ~= nil
    if not (hasBlue and hasRed) and not GOAL_MATERIALS_ATTEMPTED then
        GOAL_MATERIALS_ATTEMPTED = true
        local ok, err = pcall(loadJsonMaterialsFile, GOAL_MATERIALS_FILE)
        if not ok then
            LogWarn("beamjoy_football: team goal materials could not be loaded: " .. tostring(err))
        end
        hasBlue = scenetree.findObject("bjFootballGoalBlue") ~= nil
        hasRed = scenetree.findObject("bjFootballGoalRed") ~= nil
    end

    GOAL_MATERIALS_LOADED = hasBlue and hasRed
    if not GOAL_MATERIALS_LOADED and GOAL_MATERIALS_ATTEMPTED then
        LogWarn("beamjoy_football: team goal materials are unavailable; goal frames may use fallback material")
    end
    return GOAL_MATERIALS_LOADED
end

local function goalFrameProps(goals)
    local props = {}
    ensureGoalMaterials()
    local worldUp = vec3(0, 0, 1)
    local netShape = "art/shapes/common/BSP_box.dae"
    local netThickness = 0.06

    local function add(shape, pos, dir, stretch)
        props[#props + 1] = {
            kind = "static",
            shape = shape,
            pos = { x = pos.x, y = pos.y, z = pos.z },
            dir = { x = dir.x, y = dir.y, z = dir.z },
            up = { x = 0, y = 0, z = 1 },
            stretch = stretch,
            solid = false,
        }
    end

    -- BSP_box and the custom goal beam meshes have their origin on the bottom face. Long runs are
    -- split because BeamJoy intentionally caps a single prop's stretch at 20 metres.
    local function addVertical(shape, base, dir, height, crossX, crossY)
        local segments = math.max(1, math.ceil(height / 18))
        local segmentHeight = height / segments
        for i = 0, segments - 1 do
            add(shape, base + worldUp * (i * segmentHeight), dir,
                { x = crossX, y = crossY, z = segmentHeight + 0.015 })
        end
    end

    -- `start` is the first end of a horizontal run and `pos.z` is its bottom face.
    local function addSpan(shape, start, dir, length, thickness)
        if length <= 0 then return end
        local segments = math.max(1, math.ceil(length / 18))
        local segmentLength = length / segments
        for i = 0, segments - 1 do
            add(shape, start + dir * ((i + 0.5) * segmentLength), dir,
                { x = thickness, y = segmentLength + 0.015, z = thickness })
        end
    end

    local function gridDivisions(span, spacing, maximum)
        return math.max(1, math.min(maximum, math.ceil(span / spacing)))
    end

    for team, goal in ipairs(goals or {}) do
        if goal and goal.pos and goal.dir then
            local center = vec3(goal.pos.x, goal.pos.y, goal.pos.z)
            local outward = vec3(goal.dir.x, goal.dir.y, 0)
            if outward:length() > 1e-4 then
                outward = outward:normalized()
                local right = outward:cross(worldUp):normalized()
                local width = math.max(0.1, tonumber(goal.width) or 8)
                local height = math.max(0.1, tonumber(goal.height) or 3)
                local depth = math.max(0.5, tonumber(goal.depth) or 2)
                local frameShape = GOAL_TEAM_SHAPES[team] or GOAL_TEAM_SHAPES[1]
                -- Goal points are ground-level. Preserve any intentional lift in the saved centre,
                -- then follow the local terrain at each upright and ground rail. Keep the top plane
                -- fixed to the centre base so uneven ground cannot stretch the whole frame upward.
                -- This is visual placement only; goalCrossed and scoring/attribution stay untouched.
                local centerGroundZ = be:getSurfaceHeightBelow(center + worldUp * 10)
                local centerBaseZ = type(centerGroundZ) == "number"
                    and math.max(center.z, centerGroundZ) or center.z
                local base = vec3(center.x, center.y, centerBaseZ)
                local lift = type(centerGroundZ) == "number" and (centerBaseZ - centerGroundZ) or 0
                local function groundBaseAt(point)
                    local groundZ = be:getSurfaceHeightBelow(point + worldUp * 10)
                    return vec3(point.x, point.y,
                        type(groundZ) == "number" and (groundZ + lift) or base.z)
                end
                local function addGroundSpan(start, dir, length, thickness)
                    local segments = math.max(1, math.ceil(length / 1))
                    local segmentLength = length / segments
                    for i = 0, segments - 1 do
                        local midpoint = start + dir * ((i + 0.5) * segmentLength)
                        local segmentBase = groundBaseAt(midpoint) - dir * (segmentLength / 2)
                        addSpan(frameShape, segmentBase, dir, segmentLength, thickness)
                    end
                end
                local back = base - outward * depth
                local post = math.min(0.18, math.max(0.12, height * 0.045))
                local topZ = base.z + height
                local function addGroundPost(point, bottomOffset, topClearance, shape, crossX, crossY)
                    local start = groundBaseAt(point) + worldUp * bottomOffset
                    local postHeight = topZ - topClearance - start.z
                    if postHeight > 0.1 then
                        addVertical(shape, start, outward, postHeight, crossX, crossY)
                    end
                end

                local frontLeft = base - right * (width / 2)
                local frontRight = base + right * (width / 2)
                local backLeft = back - right * (width / 2)
                local backRight = back + right * (width / 2)

                -- The open front: two straight uprights and a single, joined crossbar.
                addGroundPost(frontLeft, 0, post, frameShape, post, post)
                addGroundPost(frontRight, 0, post, frameShape, post, post)
                addSpan(frameShape, base - right * (width / 2 + post / 2) + worldUp * (height - post),
                    right, width + post, post)

                -- A proper box-shaped goal body: rear frame plus the top and ground-level side rails.
                addGroundPost(backLeft, 0, post, frameShape, post, post)
                addGroundPost(backRight, 0, post, frameShape, post, post)
                addGroundSpan(back - right * (width / 2), right, width, post)
                addSpan(frameShape, back - right * (width / 2) + worldUp * (height - post),
                    right, width, post)
                for _, side in ipairs({ -1, 1 }) do
                    local edge = side * width / 2
                    addGroundSpan(back + right * edge, outward, depth, post)
                    addSpan(frameShape, back + right * edge + worldUp * (height - post),
                        outward, depth, post)
                end

                -- Fine, white net bars sit inside the coloured frame on the back and both side faces.
                local columns = gridDivisions(width, 1.1, 32)
                local rows = gridDivisions(height, 0.65, 20)
                for i = 1, columns - 1 do
                    local x = -width / 2 + width * i / columns
                    addGroundPost(back + right * x, netThickness, netThickness,
                        netShape, netThickness, netThickness)
                end
                for i = 1, rows - 1 do
                    local z = height * i / rows - netThickness / 2
                    addSpan(netShape, back - right * (width / 2) + worldUp * z,
                        right, width, netThickness)
                end

                local depthRows = gridDivisions(depth, 0.8, 20)
                for _, side in ipairs({ -1, 1 }) do
                    local edge = side * width / 2
                    for i = 1, depthRows - 1 do
                        local fraction = i / depthRows
                        addGroundPost(back + outward * (depth * fraction) + right * edge,
                            netThickness, netThickness, netShape, netThickness, netThickness)
                    end
                    for i = 1, rows - 1 do
                        local z = height * i / rows - netThickness / 2
                        addSpan(netShape, back + right * edge + worldUp * z,
                            outward, depth, netThickness)
                    end
                end
            end
        end
    end
    return props
end

---@param session table
local function notifyBallSpawnFailure(session)
    if M.ballSpawnFailureNotified then return end
    M.ballSpawnFailureNotified = true
    local message = "Football could not spawn the match ball. Check MaxCars and the arena ball model."
    if beamjoy_lang and beamjoy_lang.translate then
        local ok, translated = pcall(beamjoy_lang.translate,
            "beamjoy.window.main.tabs.football.errors.ballSpawn")
        if ok and type(translated) == "string" and #translated > 0 then message = translated end
    end
    LogError("beamjoy_football: ball spawn permanently failed for session " .. tostring(session.id) ..
        " ; no further attempts")
    if toast and toast.error then pcall(toast.error, message) end
end

--- The budget is tied to session + owner + epoch, so a repeated snapshot or a redundant
--- footballBallReplace nudge for the same epoch never resets it. A new epoch/owner/session gets a
--- fresh budget (legitimate reset/replacement).
---@param session table
local function ensureBallSpawnBudget(session)
    local key = tostring(session.id) .. "|" .. tostring(session.ballSpawnerID) .. "|" ..
        tostring(ballEpochOf(session))
    if M.ballSpawnBudgetKey ~= key then
        M.ballSpawnBudgetKey = key
        M.ballSpawnAttempts = 0
        M.ballSpawnNextAtMs = nil
        M.ballSpawnFailureNotified = false
    end
end

---@param session table
local function ensureBall(session)
    if (session.state ~= "COUNTDOWN" and not isPlayActive()) or not isBallOwner(session) then return end
    if not ensurePlayerVehicle(session) then return end
    local epoch = ballEpochOf(session)
    if epoch <= 0 then return end
    local resetting = session.goalResetSecondsLeft and session.goalResetSecondsLeft > 0

    -- already at the kickoff spot for this epoch : keep it frozen through the reset pause, then
    -- release it in place rather than constructing another network vehicle.
    local currentBall = M.ballLocalVid and objectByID(M.ballLocalVid)
    if M.spawnedEpoch == epoch and M.ballSessionId == session.id and currentBall and
        (not M.ballModel or currentBall.jbeam == M.ballModel) then
        if not resetting and M.ballResetFrozen then
            beamjoy_vehicles.setFreeze(M.ballLocalVid, false)
            M.ballResetFrozen = false
            M.lastBallPos = nil
        end
        return
    end

    if M.ballOwnedLocally and M.ballSessionId == session.id and M.ballLocalVid and
        resetOwnedBallForEpoch(session, epoch, resetting == true) then return end
    -- If the ball is gone during the pause, wait until the pause ends before making a replacement.
    if resetting then return end

    local spawn = ballSpawnOf(session)
    local model = ballModelOf(session)
    if not spawn or not spawn.pos or not model then return end

    ensureBallSpawnBudget(session)
    local now = GetCurrentTimeMillis()
    if M.ballSpawnAttempts >= BALL_SPAWN_MAX_ATTEMPTS then
        notifyBallSpawnFailure(session)
        return
    end
    if M.ballSpawnNextAtMs and now < M.ballSpawnNextAtMs then return end
    if M.lastBallSpawnAttemptMs and now - M.lastBallSpawnAttemptMs < BALL_SPAWN_RETRY_MS then
        return
    end
    M.ballSpawnAttempts = M.ballSpawnAttempts + 1
    M.lastBallSpawnAttemptMs = now

    destroyBall("epoch " .. tostring(M.spawnedEpoch) .. " -> " .. tostring(epoch))

    -- Spawn slightly clear of the ground first; after creation use the actual model height to place
    -- its centre exactly above the saved ground point.
    local pos = vec3(spawn.pos.x, spawn.pos.y,
        spawn.pos.z + BALL_FALLBACK_RADIUS + BALL_GROUND_CLEARANCE)
    local dir
    local opt = { pos = pos }
    if spawn.dir then
        dir = vec3(spawn.dir.x, spawn.dir.y, spawn.dir.z)
        if dir:length() > 1e-4 then opt.rot = quatFromDir(dir:normalized(), vec3(0, 0, 1)) end
    end
    local config = session.arena and session.arena.ballConfig
    if type(config) == "string" and #config > 0 then opt.config = config end

    local veh = spawnBallVehicle(model, opt)
    if not veh then
        M.ballSpawnNextAtMs = now + BALL_SPAWN_BACKOFF_MS
        return
    end

    local vid = veh:getID()
    local groundedPos = ballGroundPosition(session, vid)
    if groundedPos then
        local ok, err = pcall(function()
            beamjoy_vehicles.setVehiclePositionRotation(veh, groundedPos, dir, vec3(0, 0, 1), {
                cling = false,
                safe = false,
            })
        end)
        if not ok then
            LogWarn(string.format("beamjoy_football: grounded ball placement failed (vid=%s) : %s",
                tostring(vid), tostring(err)))
        end
    end
    M.ballLocalVid = vid
    M.ballOwnedLocally = true
    M.ballResetFrozen = false
    M.spawnedEpoch = epoch
    M.ballSessionId = session.id
    M.ballModel = model
    trackMatchBall(session, veh, vid, model)
    M.ballRemoteVID = nil
    M.ballSpawnNextAtMs = nil
    M.lastBallPos = nil
    M.ballWidth, M.ballHeight = nil, nil
    LogInfo(string.format(
        "beamjoy_football: ball spawned (session=%s epoch=%d localVID=%s model=%s config=%s pos=%.2f,%.2f,%.2f)",
        tostring(session.id), epoch, tostring(vid), tostring(model), tostring(config),
        groundedPos and groundedPos.x or pos.x,
        groundedPos and groundedPos.y or pos.y,
        groundedPos and groundedPos.z or pos.z))
end

--- Cross-client identity of the ball (BeamMP remote vehicle id), resolved lazily from BeamJoy's own
--- vehicle registry, which is populated from MPVehicleGE for local AND remote vehicles.
---@param localVid integer?
---@return integer? vid
local function ballReportVID(localVid)
    if M.ballRemoteVID then return M.ballRemoteVID end
    if not localVid then return nil end
    local entry = beamjoy_vehicles.getVehicle(localVid, true)
    if entry and entry.remoteVID then
        M.ballRemoteVID = entry.remoteVID
        LogInfo(string.format(
            "beamjoy_football: ball network identity resolved (localVID=%s remoteVID=%s owner=%s type=%s)",
            tostring(localVid), tostring(entry.remoteVID), tostring(entry.ownerName),
            tostring(entry.type)))
    end
    -- A local GE VID is not stable across clients. Never report it to the server as a fallback;
    -- wait for MPVehicleGE/BeamJoy registration to expose the shared remoteVID.
    return M.ballRemoteVID
end

--- Finds the local game object representing the match ball, on ANY client (owner or not):
---   1. the object this client spawned itself (owner side)
---   2. the remote id the server's last snapshot carries (session.ball, set on the first touch)
---   3. a scan of BeamJoy's vehicle registry for the arena's ball model owned by session.ballSpawnerID
---@param session table
---@return integer? localVid
local function resolveBallLocalVid(session)
    local key = string.format("%s|%d|%s", tostring(session.id), ballEpochOf(session),
        tostring(session.ballSpawnerID))
    if M.ballLookupKey ~= key then
        M.ballLookupKey = key
        if not (M.ballOwnedLocally and M.ballSessionId == session.id and
                M.spawnedEpoch == ballEpochOf(session)) then
            M.ballLocalVid = nil
            M.ballRemoteVID = nil
            M.ballOwnedLocally = false
        end
        M.lastBallPos = nil
        M.ballWidth, M.ballHeight = nil, nil
    end
    -- The owner's own BeamMP vehicle has remoteVehID == -1 (see MPVehicleGE.Vehicle:new),
    -- so getVehicleByRemoteID(session.ball.vid) cannot find it even though the server identity
    -- was correct. Never throw away the owner's local object because that one lookup missed:
    -- ensureBall would then treat the ball as missing and spawn a duplicate every retry.
    local ownedObject = M.ballLocalVid and objectByID(M.ballLocalVid)
    local ownedModel = ballModelOf(session)
    if M.ballOwnedLocally and M.ballSessionId == session.id and
        M.spawnedEpoch == ballEpochOf(session) and ownedObject and
        (not ownedModel or ownedObject.jbeam == ownedModel) then
        return M.ballLocalVid
    end
    if session.ball and session.ball.vid then
        local entry = beamjoy_vehicles.getVehicleByRemoteID(session.ball.vid)
        if entry and entry.veh then
            M.ballLocalVid = entry.vid
            M.ballRemoteVID = session.ball.vid
            M.ballOwnedLocally = entry.isLocal == true
            return entry.vid
        end
        M.ballLocalVid = nil
        M.ballRemoteVID = nil
    elseif M.ballLocalVid and objectByID(M.ballLocalVid) then
        return M.ballLocalVid
    end
    M.ballLocalVid = nil
    M.ballRemoteVID = nil

    -- the registry scan is the expensive fallback : no more than twice a second while the ball has
    -- not shown up yet
    local now = GetCurrentTimeMillis()
    if M.lastBallLookupMs and now - M.lastBallLookupMs < 500 then return nil end
    M.lastBallLookupMs = now

    local model = ballModelOf(session)
    if not model then return nil end
    ---@type BJVehicle?
    local found
    beamjoy_vehicles.vehicles:forEach(function(v)
        if found or v.jbeam ~= model then return end
        if session.ballSpawnerID and v.ownerID ~= session.ballSpawnerID then return end
        found = v
    end)
    if found then
        M.ballLocalVid = found.vid
        M.ballRemoteVID = found.remoteVID
        M.ballOwnedLocally = found.isLocal == true
        return found.vid
    end
end

--- World position of the ball object. `NGVehicle:getPosition()` is the accessor the rest of this
--- codebase uses for both player cars and spawned vehicles (delivery.lua, busRun.lua, stations.lua).
---@param vid integer
---@return vec3?
local function ballWorldPos(vid)
    local obj = be:getObjectByID(vid)
    if not obj then return nil end
    local ok, pos = pcall(function() return obj:getPosition() end)
    if not ok or not pos then return nil end
    return vec3(pos)
end

---@param vid integer
local function rememberBallExtents(vid)
    if M.ballWidth and M.ballHeight then return end
    local obj = be:getObjectByID(vid)
    if not obj then return end
    local okW, w = pcall(function() return obj:getInitialWidth() end)
    local okH, h = pcall(function() return obj:getInitialHeight() end)
    M.ballWidth = (okW and tonumber(w)) or 0
    M.ballHeight = (okH and tonumber(h)) or 0
end

--- Rate-limited diagnostic : every collision id on the local car, its BeamJoy type (so "is it a
--- PROP?" is answerable from the log) and whether it is the tracked ball.
---@param ownVid integer
---@param collisions table
---@param ballVid integer?
local function logContactProbe(ownVid, collisions, ballVid)
    local now = GetCurrentTimeMillis()
    if M.lastContactLogMs and now - M.lastContactLogMs < CONTACT_LOG_INTERVAL_MS then return end
    M.lastContactLogMs = now

    local parts = {}
    for otherVid in pairs(collisions) do
        local entry = beamjoy_vehicles.vehicles[otherVid]
        local isProp = entry ~= nil and entry.type == beamjoy_vehicles.TYPES.PROP
        parts[#parts + 1] = string.format("%s{jbeam=%s,type=%s,prop=%s,owner=%s,ball=%s}",
            tostring(otherVid),
            tostring(entry and entry.jbeam or "?"),
            tostring(entry and entry.type or "?"),
            tostring(isProp),
            tostring(entry and entry.ownerName or "?"),
            tostring(ballVid ~= nil and otherVid == ballVid))
    end
    LogInfo(string.format("beamjoy_football: contact probe car=%s ball=%s collisions=[%s]",
        tostring(ownVid), tostring(ballVid), table.concat(parts, ", ")))
end

--- Contact probe : does the local car's collision list contain the ball? Uses exactly the
--- map.objects[...].objectCollisions shape derbyRunner already relies on for car-to-car contact.
---@param session table
local function probeContacts(session)
    if not isPlayActive() then return end
    local participant = selfParticipant()
    if not participant or participant.team == nil then return end
    if (tonumber(session.goalResetSecondsLeft) or 0) > 0 or session.kickoffFrozen then return end
    if ballInteractionGuarded() then return end

    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh then return end
    local data = map and map.objects and map.objects[own.vid]
    if not data then return end
    local collisions = data.objectCollisions
    if not collisions then
        local now = GetCurrentTimeMillis()
        if not M.lastNoCollisionLogMs or now - M.lastNoCollisionLogMs >= NO_COLLISION_LOG_INTERVAL_MS then
            M.lastNoCollisionLogMs = now
            LogInfo(string.format(
                "beamjoy_football: car %s exposes no objectCollisions table (contact probe idle)",
                tostring(own.vid)))
        end
        return
    end

    local ballVid = resolveBallLocalVid(session)
    logContactProbe(own.vid, collisions, ballVid)
    if not ballVid then return end

    local touching = false
    for otherVid in pairs(collisions) do
        local candidate = tonumber(otherVid) or otherVid
        if candidate == ballVid then
            touching = true
            break
        end
    end
    if not touching then return end

    local now = GetCurrentTimeMillis()
    if M.lastTouchSentMs and now - M.lastTouchSentMs < TOUCH_REPORT_INTERVAL_MS then return end
    local reportVid = ballReportVID(ballVid)
    if not reportVid then return end
    M.lastTouchSentMs = now
    beamjoy_communications.send("footballTouch", session.id, reportVid, BALL_KEY, ballEpochOf(session))
end

--- Sweeps the ball's frame-to-frame segment through one goal plane. `goal.dir` is the arena's unit
--- vector pointing OUT of the defended goal (see football.lua), so the ball is going in when the
--- projected forward distance switches from positive (field side) to zero/negative (inside).
--- Lateral/vertical bounds use the goal's own width/height, widened by half the ball's size so the
--- centre-point test does not need to thread the opening perfectly.
---@param prev vec3
---@param cur vec3
---@param goal {pos:{x:number,y:number,z:number}, dir:{x:number,y:number,z:number}, width:number, height:number}
---@return boolean
local function goalCrossed(prev, cur, goal)
    if not goal or not goal.pos or not goal.dir then return false end
    local center = vec3(goal.pos.x, goal.pos.y, goal.pos.z)
    -- Goal frames are vertical, so use the same horizontal normal as goalFrameProps even if an
    -- arena saved a direction with a small pitch component.
    local dir = vec3(goal.dir.x, goal.dir.y, 0)
    if dir:length() < 1e-4 then return false end
    dir = dir:normalized()

    local prevOffset = prev - center
    local curOffset = cur - center
    local prevForward = prevOffset:dot(dir)
    local curForward = curOffset:dot(dir)
    if not (prevForward > 0 and curForward <= 0) then return false end

    local denom = prevForward - curForward
    local t = denom ~= 0 and (prevForward / denom) or 0
    local hit = prev + (cur - prev) * t

    local up = vec3(0, 0, 1)
    local right = dir:cross(up)
    if right:length() < 1e-4 then right = vec3(1, 0, 0) end
    right = right:normalized()
    local offset = hit - center
    local lateral = math.abs(offset:dot(right))
    -- goal.pos is the bottom-centre of the opening (goalFrameProps and the server's bounds
    -- validator both build the frame upward from it). The old |offset.z| test only accepted the
    -- lower half of a goal and accepted points below the ground; keep the same ball-radius
    -- leniency, but measure the opening from its base to base + height.
    local vertical = offset:dot(up)

    local leniency = math.max(M.ballWidth or 0, M.ballHeight or 0) / 2
    local halfWidth = (tonumber(goal.width) or 0) / 2
    local height = tonumber(goal.height) or 0
    return lateral <= halfWidth + leniency and
        vertical >= -leniency and vertical <= height + leniency
end

--- A crossing detected while the ball's network identity was not available yet must not be lost.
--- Keep exactly one candidate, bound to the session/epoch/owner and the exact local object. It is
--- sent only once a real network VID appears, and dropped on reset/leave/FINISHED/expiry.
---@param session table
local function pendingGoalActive(session)
    local pending = M.pendingGoal
    if not pending then return nil end
    if pending.sessionId ~= session.id or pending.ownerID ~= session.ballSpawnerID or
        pending.epoch ~= ballEpochOf(session) or session.state ~= "PLAY" or
        (tonumber(session.goalResetSecondsLeft) or 0) > 0 or session.kickoffFrozen then
        M.pendingGoal = nil
        return nil
    end
    if objectByID(pending.localVid) ~= pending.object then
        M.pendingGoal = nil
        return nil
    end
    if GetCurrentTimeMillis() - pending.at > GOAL_PENDING_TIMEOUT_MS then
        M.pendingGoal = nil
        return nil
    end
    return pending
end

---@param session table
---@param pending table
local function flushPendingGoal(session, pending)
    local reportVid = ballReportVID(pending.localVid)
    if not reportVid then return false end
    M.goalReportedEpoch = pending.epoch
    M.goalSeq = M.goalSeq + 1
    LogInfo(string.format(
        "beamjoy_football: goal candidate recovered (epoch=%d defendedTeam=%d ball=%s seq=%d)",
        pending.epoch, pending.goalTeam, tostring(reportVid), M.goalSeq))
    beamjoy_communications.send("footballGoal", session.id, pending.goalTeam, reportVid,
        BALL_KEY, M.goalSeq, pending.epoch)
    M.pendingGoal = nil
    return true
end

--- Goal monitor : samples the synchronized ball position every frame and reports at most one
--- candidate per ball epoch (the server's own debounce / sequence checks remain the authority).
---@param session table
local function probeGoals(session)
    if not isPlayActive() then return end
    if (tonumber(session.goalResetSecondsLeft) or 0) > 0 or session.kickoffFrozen then
        M.pendingGoal = nil
        return
    end
    local epoch = ballEpochOf(session)
    if epoch <= 0 then return end
    local pending = pendingGoalActive(session)
    if pending then
        flushPendingGoal(session, pending)
        return
    end
    if M.goalReportedEpoch == epoch then return end

    local ballVid = resolveBallLocalVid(session)
    if not ballVid then return end
    rememberBallExtents(ballVid)
    local pos = ballWorldPos(ballVid)
    if not pos then return end
    local prev = M.lastBallPos
    M.lastBallPos = pos
    if ballInteractionGuarded() then return end
    if not prev then return end

    local arena = session.arena or {}
    local goals = arena.goals or {}
    for team = 1, 2 do
        local goal = goals[team]
        if goalCrossed(prev, pos, goal) then
            local reportVid = ballReportVID(ballVid)
            if reportVid then
                M.goalReportedEpoch = epoch
                M.goalSeq = M.goalSeq + 1
                LogInfo(string.format(
                    "beamjoy_football: goal candidate (epoch=%d defendedTeam=%d ball=%s seq=%d)",
                    epoch, team, tostring(reportVid), M.goalSeq))
                beamjoy_communications.send("footballGoal", session.id, team, reportVid, BALL_KEY,
                    M.goalSeq, epoch)
            else
                -- The crossing is real, but the registry has not exposed the shared network ID
                -- yet. Keep one candidate for a short, bounded time instead of losing the goal.
                M.pendingGoal = {
                    sessionId = session.id,
                    epoch = epoch,
                    ownerID = session.ballSpawnerID,
                    localVid = ballVid,
                    object = objectByID(ballVid),
                    goalTeam = team,
                    at = GetCurrentTimeMillis(),
                }
                LogInfo(string.format(
                    "beamjoy_football: goal candidate pending network id (epoch=%d defendedTeam=%d vid=%s)",
                    epoch, team, tostring(ballVid)))
            end
            return
        end
    end
end

-- Owner-only OOB candidate. The server confirms it against BeamMP's latest synced ball
-- position; clients never provide an authoritative position. Goal probe runs first, so a
-- crossing of a goal plane takes precedence over crossing the arena boundary this frame.
local function probeOutOfBounds(session)
    local bounds = session.arena and session.arena.bounds
    if not bounds or not isPlayActive() or not isBallOwner(session) or
        (tonumber(session.goalResetSecondsLeft) or 0) > 0 or session.kickoffFrozen or
        ballInteractionGuarded() then return end
    local epoch = ballEpochOf(session)
    if epoch < 1 or M.goalReportedEpoch == epoch then return end
    -- A crossing that is still waiting for its network ID gets a short head start over OOB, so a
    -- goal through the net is not converted into an OOB reset of the same frame. The pending
    -- candidate expires on its own; it can never block OOB for the rest of the epoch.
    local pending = pendingGoalActive(session)
    if pending and GetCurrentTimeMillis() - pending.at < GOAL_PENDING_OOB_GRACE_MS then return end
    local vid = resolveBallLocalVid(session)
    if not vid or not M.ballOwnedLocally then return end
    local remoteVID = ballReportVID(vid)
    if not remoteVID then return end
    local now = GetCurrentTimeMillis()
    if M.identityReportEpoch ~= epoch or not M.identityReportAtMs or
        now - M.identityReportAtMs >= 1000 then
        M.identityReportEpoch, M.identityReportAtMs = epoch, now
        beamjoy_communications.send("footballBallIdentity", session.id, epoch, remoteVID, BALL_KEY)
    end
    local pos = ballWorldPos(vid)
    if not pos then return end
    local angle = math.rad(tonumber(bounds.yaw) or 0)
    local dx, dy = pos.x - bounds.center.x, pos.y - bounds.center.y
    local x = dx * math.cos(angle) + dy * math.sin(angle)
    local y = -dx * math.sin(angle) + dy * math.cos(angle)
    rememberBallExtents(vid)
    local radius = math.max(0.3, (tonumber(M.ballWidth) or 0) / 2,
        (tonumber(M.ballHeight) or 0) / 2)
    if math.abs(x) <= bounds.width / 2 + radius and
        math.abs(y) <= bounds.length / 2 + radius and
        pos.z >= bounds.center.z - radius and
        pos.z <= bounds.center.z + bounds.height + radius then return end
    if M.oobReportEpoch == epoch and M.oobReportAtMs and now - M.oobReportAtMs < 500 then return end
    M.oobReportEpoch, M.oobReportAtMs = epoch, now
    beamjoy_communications.send("footballOutOfBounds", session.id, epoch, remoteVID, BALL_KEY)
end

---@param session table
local function applyKickoffFreeze(session)
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.veh.jbeam == beamjoy_vehicles.WALKING or
        own.type == beamjoy_vehicles.TYPES.PROP then return end
    local want = session.state == "COUNTDOWN" or (session.state == "PLAY" and
        (session.kickoffFrozen == true or (tonumber(session.goalResetSecondsLeft) or 0) > 0 or
            M.teleportPending or M.respawnLockedUntilMs ~= nil))
    if want == M.kickoffFrozen and (M.frozenVid == own.vid or not want) then return end
    if M.frozenVid and M.frozenVid ~= own.vid then beamjoy_vehicles.setFreeze(M.frozenVid, false) end
    M.kickoffFrozen = want
    M.frozenVid = want and own.vid or nil
    beamjoy_vehicles.setFreeze(own.vid, want)
end

local function releaseFreeze()
    if M.frozenVid then beamjoy_vehicles.setFreeze(M.frozenVid, false) end
    M.frozenVid = nil
    M.kickoffFrozen = false
end

local function clearRespawnLock()
    local vid = M.respawnVid
    M.respawnLockedUntilMs = nil
    M.respawnVid = nil
    M.lastRespawnSeconds = nil
    if not vid then return end
    async.removeTask("ghostFootballRespawnForce-" .. vid)
    beamjoy_vehicles.setGhostReason(vid, "footballRespawn", false, true)
    beamjoy_vehicles.setGhostReason(vid, "respawn", false)
    extensions.hook("onBJScenarioChanged")
end

-- The shared vehicle reset handler also schedules a freeroam "respawn" ghost timer.
-- Football's shorter (or disabled) cooldown must not inherit that timer.
local function clearSharedRespawnProtection(vid, force)
    async.removeTask("ghostRespawnProtect-" .. vid)
    async.removeTask("ghostRespawnProtectForce-" .. vid)
    beamjoy_vehicles.setGhostReason(vid, "respawn", false, force)
end

local function updateRespawnLock()
    if not M.respawnLockedUntilMs then return end
    local now = GetCurrentTimeMillis()
    if now >= M.respawnLockedUntilMs then
        local vid = M.respawnVid
        M.respawnLockedUntilMs = nil
        M.respawnVid = nil
        M.lastRespawnSeconds = nil
        if vid then
            beamjoy_vehicles.setGhostReason(vid, "footballRespawn", false, false, false)
            clearSharedRespawnProtection(vid)
            async.removeTask("ghostFootballRespawnForce-" .. vid)
            async.delayTask(function()
                if not M.respawnLockedUntilMs then
                    beamjoy_vehicles.setGhostReason(vid, "footballRespawn", false, true)
                    beamjoy_vehicles.setGhostReason(vid, "respawn", false, true)
                end
            end, 2000, "ghostFootballRespawnForce-" .. vid)
        end
        extensions.hook("onBJScenarioChanged")
        pushHud(M.session)
        return
    end
    local own = beamjoy_vehicles.getCurrentOwn()
    if own and own.vid == M.respawnVid and own.veh.froze ~= "1" then
        beamjoy_vehicles.setFreeze(own.vid, true)
    end
    local seconds = math.ceil((M.respawnLockedUntilMs - now) / 1000)
    if M.lastRespawnSeconds ~= seconds then
        M.lastRespawnSeconds = seconds
        pushHud(M.session)
    end
end

local function clearMatchGhost()
    if not M.ghostVid then return end
    local vid = M.ghostVid
    M.ghostVid = nil
    M.ghostActive = false
    async.removeTask("ghostFootballForce-" .. vid)
    beamjoy_vehicles.setGhostReason(vid, "football", false, true)
end

--- Ghost the grid and post-goal reset only; release in lockstep with the matching vehicle freeze.
local function updateMatchGhost(session)
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.veh.jbeam == beamjoy_vehicles.WALKING or
        own.type == beamjoy_vehicles.TYPES.PROP then return end
    if M.ghostVid and M.ghostVid ~= own.vid then clearMatchGhost() end
    local want = session.state == "COUNTDOWN" or (session.state == "PLAY" and
        (M.teleportPending or session.kickoffFrozen or (tonumber(session.goalResetSecondsLeft) or 0) > 0))
    if want then
        if M.ghostActive or not beamjoy_vehicles.vehicles[own.vid] then return end
        M.ghostVid = own.vid
        M.ghostActive = true
        async.removeTask("ghostFootballForce-" .. own.vid)
        beamjoy_vehicles.setGhostReason(own.vid, "football", true)
    elseif M.ghostActive then
        local vid = M.ghostVid
        M.ghostActive = false
        beamjoy_vehicles.setGhostReason(vid, "football", false)
        -- Match protection ends with the kickoff freeze. The forced clear is needed here because
        -- other ghost reasons (notably freeroam respawn protection) may have their own timers.
        async.removeTask("ghostFootballForce-" .. vid)
        beamjoy_vehicles.setGhostReason(vid, "football", false, true)
        M.ghostVid = nil
    end
end

local function restoreSpawnQueue()
    if not M.spawnQueueForced then return end
    M.spawnQueueForced = false
    settings.setValue("enableSpawnQueue", M.previousSpawnQueueSetting == true)
    M.previousSpawnQueueSetting = nil
end

local function restoreMatchCamera()
    local previous = M.previousCamera
    M.previousCamera = nil
    if not previous or not beamjoy_vehicles.getCurrentOwn() then return end
    if previous == camera.CAMERAS.FREE or previous == camera.CAMERAS.BIG_MAP or
        previous == camera.CAMERAS.CINEMATIC or previous == camera.CAMERAS.STEADYCAM then
        previous = camera.CAMERAS.ORBIT
    end
    camera.setCamera(previous)
    camera.resetCamera()
end

---@param session table
local function notifyHandoutFailure(session)
    if M.handoutFailureNotified then return end
    M.handoutFailureNotified = true
    local message = "Football could not hand out the preset vehicle. Check MaxCars and the vehicle preset."
    if beamjoy_lang and beamjoy_lang.translate then
        local ok, translated = pcall(beamjoy_lang.translate,
            "beamjoy.window.main.tabs.football.errors.presetSpawn")
        if ok and type(translated) == "string" and #translated > 0 then message = translated end
    end
    LogError("beamjoy_football: preset vehicle handout permanently failed for session " ..
        tostring(session.id) .. " ; no further attempts")
    if toast and toast.error then pcall(toast.error, message) end
end

local function startCountdown(session, participant)
    if not session or not participant then return end
    local now = GetCurrentTimeMillis()
    local sameSession = M.preparedSessionId == session.id
    local current = M.playerCarVid and objectByID(M.playerCarVid)

    if sameSession and M.handoutIssuedAtMs and current then return end
    if sameSession and M.handoutIssuedAtMs and not current and
        now - M.handoutIssuedAtMs > HANDOUT_LATE_REJECT_MS then
        -- The issued car has been gone for longer than a late server reject could explain. Do not
        -- replace a car the player deliberately removed after the kickoff window.
        if not M.handoutFailed then
            M.handoutFailed = true
            notifyHandoutFailure(session)
        end
        return
    end
    if sameSession and M.handoutFailed then return end
    if M.handoutPending then return end
    if sameSession and M.handoutNextAttemptMs and now < M.handoutNextAttemptMs then return end

    if not sameSession then
        M.preparedSessionId = session.id
        M.handoutAttempts = 0
        M.handoutNextAttemptMs = nil
        M.handoutIssuedAtMs = nil
        M.handoutFailed = false
        M.handoutFailureNotified = false
    end
    if M.handoutAttempts >= HANDOUT_MAX_ATTEMPTS then
        M.handoutFailed = true
        notifyHandoutFailure(session)
        return
    end

    if not M.countdownPrepared or not sameSession then
        M.countdownPrepared = true
        if not M.spawnQueueForced then
            M.spawnQueueForced = true
            M.previousSpawnQueueSetting = settings.getValue("enableSpawnQueue") == true
            settings.setValue("enableSpawnQueue", true)
        end
        flushSpawnQueue()
        beamjoy_communications_ui.closeWindow("config")
        if beamjoy_ui_activityEditor then beamjoy_ui_activityEditor.onClose() end
        M.previousCamera = camera.getCamera()
    end

    M.handoutAttempts = M.handoutAttempts + 1
    M.handoutPending = true
    M.handoutNextAttemptMs = nil
    local previousOwn = beamjoy_vehicles.getCurrentOwn()
    local previousIsBall = previousOwn and session.arena and
        (previousOwn.veh and previousOwn.veh.jbeam == session.arena.ballModel or
            previousOwn.type == beamjoy_vehicles.TYPES.PROP)
    local restore = previousIsBall and nil or captureRestoreVehicle(previousOwn)
    spawnCountdownVehicle(session, participant, previousOwn, restore, function(ok, permanent)
        if M.preparedSessionId ~= session.id then return end
        M.handoutPending = false
        if M.session ~= session then return end
        if ok then
            M.handoutIssuedAtMs = GetCurrentTimeMillis()
            M.handoutFailed = false
            M.handoutNextAttemptMs = nil
            local vid = M.playerCarVid
            if vid and be:getObjectByID(vid) then
                M.frozenVid = vid
                beamjoy_vehicles.setFreeze(vid, true)
                applyTeamColor(participant)
                camera.setCamera(camera.CAMERAS.EXTERNAL)
            end
            return
        end
        if permanent or M.handoutAttempts >= HANDOUT_MAX_ATTEMPTS then
            M.handoutFailed = true
            notifyHandoutFailure(session)
            return
        end
        M.handoutNextAttemptMs = GetCurrentTimeMillis() + HANDOUT_RETRY_DELAY_MS
        async.removeTask("footballHandoutRetry-" .. session.id)
        async.delayTask(function()
            if M.session == session and M.preparedSessionId == session.id and not M.handoutPending then
                local nextParticipant = selfParticipant() or participant
                M.handoutNextAttemptMs = nil
                startCountdown(session, nextParticipant)
            end
        end, HANDOUT_RETRY_DELAY_MS, "footballHandoutRetry-" .. session.id)
    end)
end

--- Server increments ballEpoch only on an accepted goal; never use local goal candidates to move
--- players. The epoch also starts at 1 for the opening kickoff. A missed/early compact tick is
--- harmless: the pending placement is retried until the local car becomes available.
local function queueTeamSpawn(session)
    local epoch = tonumber(session.ballEpoch) or 0
    if session.state ~= "PLAY" or epoch < 1 or M.placedEpoch == epoch or M.teleportEpoch == epoch then return end
    M.teleportEpoch = epoch
    M.teleportPending = true
    M.teleportDeadlineMs = GetCurrentTimeMillis() + TELEPORT_RETRY_LIMIT_MS
end

---@param session table
local function tryTeleport(session)
    if not M.teleportPending then return end
    if session.state ~= "PLAY" then
        M.teleportPending = false
        M.teleportEpoch = nil
        return
    end
    local participant = selfParticipant()
    if not participant or not participant.spawnPos then
        M.teleportPending = false
        M.teleportEpoch = nil
        return
    end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or not own.veh or own.veh.jbeam == beamjoy_vehicles.WALKING or
        own.type == beamjoy_vehicles.TYPES.PROP then
        if M.teleportDeadlineMs and GetCurrentTimeMillis() >= M.teleportDeadlineMs then
            M.teleportPending = false
            M.teleportEpoch = nil
            LogWarn("beamjoy_football: no local car to place on the arena spawn, giving up")
        end
        return
    end

    local pos = vec3(participant.spawnPos.x, participant.spawnPos.y, participant.spawnPos.z)
    local dir = participant.spawnDir and
        vec3(participant.spawnDir.x, participant.spawnDir.y, participant.spawnDir.z) or nil
    M.placingTeamSpawn = true
    local placingEpoch = M.teleportEpoch
    local goalTeleport = placingEpoch and placingEpoch > 1
    if goalTeleport then
        M.goalTeleportVid = own.vid
        M.goalTeleportEpoch = placingEpoch
        M.goalTeleportUntilMs = GetCurrentTimeMillis() + 500
    end
    local ok, err = pcall(beamjoy_vehicles.setVehiclePositionRotation, own.veh, pos, dir,
        vec3(0, 0, 1), { cling = false })
    M.placingTeamSpawn = false
    if not ok then
        if goalTeleport and M.goalTeleportEpoch == placingEpoch then
            M.goalTeleportVid, M.goalTeleportEpoch, M.goalTeleportUntilMs = nil, nil, nil
        end
        LogWarn("beamjoy_football: team spawn placement failed: " .. tostring(err))
        return
    end
    -- The teleport may raise onVehicleResetted after this call returns; it is not a player repair.
    M.ignoreResetVid = own.vid
    M.ignoreResetUntilMs = GetCurrentTimeMillis() + 500
    M.placedEpoch = M.teleportEpoch
    M.teleportPending = false
    M.teleportEpoch = nil
    if goalTeleport then
        local sessionAtPlacement = session
        -- The shared vehicles hook can add the generic `respawn` reason to this scripted goal
        -- teleport. Remove only that reason, after the hook stack has run, and bound the cleanup to
        -- this exact car/epoch. The football reason and kickoff freeze remain until goal pause ends.
        local function clearGoalTeleportRespawn()
            if M.goalTeleportVid ~= own.vid or M.goalTeleportEpoch ~= placingEpoch then return end
            if M.session ~= sessionAtPlacement then return end
            if M.respawnVid == own.vid and M.respawnLockedUntilMs then return end
            clearSharedRespawnProtection(own.vid, true)
        end
        async.delayTask(clearGoalTeleportRespawn, 0,
            "footballGoalTeleportRespawn-" .. own.vid .. "-" .. placingEpoch)
        local resetSec = math.clamp(tonumber(session.settings and session.settings.goalResetDelaySec) or 2,
            0, 30)
        async.delayTask(function()
            clearGoalTeleportRespawn()
            if M.goalTeleportVid == own.vid and M.goalTeleportEpoch == placingEpoch then
                M.goalTeleportVid, M.goalTeleportEpoch, M.goalTeleportUntilMs = nil, nil, nil
            end
        end, resetSec * 1000 + 500, "footballGoalTeleportRespawnBound-" .. own.vid .. "-" .. placingEpoch)
    end
    LogInfo(string.format("beamjoy_football: player %s placed on team %s spawn (vid=%s)",
        tostring(participant.playerName), tostring(participant.team), tostring(own.vid)))
end

local function cleanupAll(reason)
    local wasInMatch = M.session and (M.session.state == "COUNTDOWN" or M.session.state == "PLAY")
    destroyBall(reason)
    cleanupMatchBalls(reason, nil)
    M.matchBallObjects = {}
    beamjoy_props.hide("footballArena")
    releaseFreeze()
    clearRespawnLock()
    clearMatchGhost()
    restoreMatchCamera()
    camera.unblockCameras()
    restoreTeamColor()
    M.session = nil
    M.playSessionId = nil
    M.teleportPending = false
    M.teleportDeadlineMs = nil
    M.teleportEpoch = nil
    M.placedEpoch = nil
    M.goalSeq = 0
    M.goalReportedEpoch = nil
    M.oobReportEpoch, M.oobReportAtMs = nil, nil
    M.identityReportEpoch, M.identityReportAtMs = nil, nil
    M.lastTouchSentMs = nil
    M.lastContactLogMs = nil
    M.lastNoCollisionLogMs = nil
    M.lastBallSpawnAttemptMs = nil
    restoreSpawnQueue()
    M.playerCarVid = nil
    M.preparedSessionId = nil
    M.countdownPrepared = false
    M.handoutPending = false
    M.handoutAttempts = 0
    M.handoutNextAttemptMs = nil
    M.handoutIssuedAtMs = nil
    M.handoutFailed = false
    M.handoutFailureNotified = false
    M.ballReadyAckKey = nil
    M.ballReadyAckSentMs = nil
    M.pendingGoal = nil
    M.ballSpawnBudgetKey = nil
    M.ballSpawnAttempts = 0
    M.ballSpawnNextAtMs = nil
    M.ballSpawnFailureNotified = false
    M.lastBallLookupMs = nil
    M.lastBallPos = nil
    M.ballInteractionGuardUntilMs = nil
    M.ignoreResetVid = nil
    M.ignoreResetUntilMs = nil
    M.goalTeleportVid, M.goalTeleportEpoch, M.goalTeleportUntilMs = nil, nil, nil
    pushHud(nil)
    if wasInMatch then extensions.hook("onBJScenarioChanged") end
    LogInfo("beamjoy_football: client state cleared (" .. tostring(reason) .. ")")
end

---@param session table
local function onSessionUpdate(session)
    if type(session) ~= "table" then return end
    local previousState = M.session and M.session.state or nil
    local previousEpoch = M.session and ballEpochOf(M.session) or 0
    local previousSessionId = M.session and M.session.id
    if M.pendingGoal and (M.pendingGoal.sessionId ~= session.id or
        M.pendingGoal.epoch ~= ballEpochOf(session) or
        M.pendingGoal.ownerID ~= session.ballSpawnerID) then
        M.pendingGoal = nil
    end
    if session.state ~= "PLAY" then M.pendingGoal = nil end
    if previousSessionId and previousSessionId ~= session.id then
        destroyBall("session changed", previousSessionId)
    end
    if previousSessionId ~= session.id then
        M.ballReadyAckKey = nil
        M.ballReadyAckSentMs = nil
        M.handoutPending = false
    end
    M.session = session
    if session.state == "PLAY" and ballEpochOf(session) ~= previousEpoch then
        M.ballInteractionGuardUntilMs = GetCurrentTimeMillis() + 750
        M.lastBallPos = nil
    end
    local participant = selfParticipant()
    if not participant then
        cleanupAll("not a participant")
        return
    end

    if session.state == "COUNTDOWN" then
        blockMatchCameras()
        startCountdown(session, participant)
        if previousState ~= "COUNTDOWN" then
            beamjoy_props.hide("footballArena")
            restoreTeamColor()
        end
    elseif session.state == "PLAY" then
        blockMatchCameras()
        startCountdown(session, participant)
        restoreMatchCamera()
        flushSpawnQueue()
        restoreSpawnQueue()
        -- Put the goals first so large user-authored prop lists cannot consume the shared expansion
        -- budget before the actual goals are added.
        local arenaProps = goalFrameProps(session.arena and session.arena.goals)
        for _, prop in ipairs(session.arena and session.arena.props or {}) do
            arenaProps[#arenaProps + 1] = prop
        end
        beamjoy_props.show("footballArena", arenaProps, {
            collision = true,
            signature = "football:" .. tostring(session.id),
        })
        if M.playSessionId ~= session.id then
            M.playSessionId = session.id
            M.placedEpoch = nil
            M.teleportEpoch = nil
            M.goalSeq = 0
            M.goalReportedEpoch = nil
            M.lastBallPos = nil
            M.ballInteractionGuardUntilMs = GetCurrentTimeMillis() + 750
        end
        if previousSessionId ~= session.id or ballEpochOf(session) ~= previousEpoch then
            queueTeamSpawn(session)
        end
        ensurePlayerVehicle(session)
        ensureBall(session)
    elseif session.state == "FINISHED" then
        camera.unblockCameras()
        restoreMatchCamera()
        clearRespawnLock()
        clearMatchGhost()
        beamjoy_props.hide("footballArena")
        destroyBall("match finished")
        releaseFreeze()
        restoreTeamColor()
        M.teleportPending = false
        M.teleportEpoch = nil
        M.playSessionId = nil
    else -- LOBBY
        camera.unblockCameras()
        restoreMatchCamera()
        clearRespawnLock()
        clearMatchGhost()
        restoreSpawnQueue()
        beamjoy_props.hide("footballArena")
        destroyBall("state " .. tostring(session.state))
        releaseFreeze()
        restoreTeamColor()
        M.teleportPending = false
        M.teleportEpoch = nil
        M.playSessionId = nil
        M.lastBallPos = nil
    end

    -- ownership moved away from this client : never keep a ball we no longer own. Check the
    -- registry too, because the active pointer may already be lost while old duplicates remain.
    local trackedHere = false
    for _, entry in ipairs(M.matchBallObjects or {}) do
        if entry.sessionId == session.id then trackedHere = true; break end
    end
    if (M.ballLocalVid or trackedHere) and session.ballSpawnerID ~= participant.playerID then
        destroyBall("ownership moved", session.id)
    end
    if previousState ~= session.state or previousSessionId ~= session.id then
        extensions.hook("onBJScenarioChanged")
    end
    pushHud(M.session)
end

local function onSessionTick(tick)
    local session = M.session
    if type(tick) ~= "table" or not session or session.id ~= tick.id then return end
    local previousEpoch = ballEpochOf(session)
    beamjoy_football.applySessionTick(session, tick)
    if ballEpochOf(M.session) ~= previousEpoch then
        M.pendingGoal = nil
        M.lastBallPos = nil
        M.ballInteractionGuardUntilMs = GetCurrentTimeMillis() + 750
        queueTeamSpawn(session)
    end
    -- The input action filter is cached. Kickoff/goal pauses come and go via compact ticks, so
    -- release or reapply its Recover gate when their state changes (not just on full snapshots).
    if session.state == "PLAY" then extensions.hook("onBJScenarioChanged") end
    pushHud(M.session)
end

---@param sessionId string
local function onSessionRemoved(sessionId)
    if not M.session or M.session.id ~= sessionId then return end
    cleanupAll("session removed")
end

--- Explicit reset nudge from the server (same owner, new epoch). Reposition and freeze the existing
--- networked prop during the goal pause instead of deleting and respawning it.
---@param payload table?
local function onBallReplace(payload)
    if type(payload) ~= "table" then return end
    local session = M.session
    if not session or payload.sessionId ~= session.id then return end
    local participant = selfParticipant()
    if not participant or session.ballSpawnerID ~= participant.playerID then return end
    local epoch = tonumber(payload.epoch) or 0
    if epoch > ballEpochOf(session) then
        -- The explicit replace event can arrive a frame before the compact session tick. Advance
        -- the local epoch now so the regular onUpdate loop does not revert the ball to the old one.
        session.ballEpoch = epoch
        session.goalResetSecondsLeft = tonumber(payload.goalResetSecondsLeft) or 0
        M.pendingGoal = nil
        queueTeamSpawn(session)
        if not resetOwnedBallForEpoch(session, epoch, session.goalResetSecondsLeft > 0) then
            destroyBall("goal replace epoch " .. tostring(epoch))
        end
    end
    M.lastBallSpawnAttemptMs = nil
end

local function onUpdate()
    local session = M.session
    if not session then return end
    if session.state == "COUNTDOWN" then
        ensureBall(session)
        local vid = resolveBallLocalVid(session)
        local epoch = ballEpochOf(session)
        local remoteVID = vid and ballReportVID(vid) or nil
        local ackKey = tostring(session.id) .. "|" .. tostring(epoch)
        local now = GetCurrentTimeMillis()
        if vid and remoteVID and epoch > 0 and (M.ballReadyAckKey ~= ackKey or
                not M.ballReadyAckSentMs or now - M.ballReadyAckSentMs >= 1000) then
            M.ballReadyAckKey = ackKey
            M.ballReadyAckSentMs = now
            beamjoy_communications.send("footballBallReady", session.id, epoch, remoteVID, BALL_KEY)
        end
        applyKickoffFreeze(session)
        updateMatchGhost(session)
        return
    end
    if session.state == "PLAY" then
        ensurePlayerVehicle(session)
        local own = beamjoy_vehicles.getCurrentOwn()
        if not M.teleportPending and M.placedEpoch ~= ballEpochOf(session) and own and own.veh and
            own.veh.jbeam ~= beamjoy_vehicles.WALKING and
            own.type ~= beamjoy_vehicles.TYPES.PROP then queueTeamSpawn(session) end
    end
    applyKickoffFreeze(session)
    tryTeleport(session)
    updateMatchGhost(session)
    if session.state ~= "PLAY" then return end

    updateRespawnLock()
    applyKickoffFreeze(session)
    applyTeamColor(selfParticipant())
    ensureBall(session)
    probeContacts(session)
    probeGoals(session)
    probeOutOfBounds(session)
end

--- Same input-filter guard used by Escort: Ctrl node grabbing must not move a participant's
--- vehicle (or the ball) during a match. Do not alter free-roam or other modes.
local function onBJRequestRestrictions(restrictions)
    if not M.session or not selfParticipant() then return end
    local state = M.session.state
    if state ~= "COUNTDOWN" and state ~= "PLAY" then return end
    restrictions:addAll({
        "nodegrabberAction", "nodegrabberGrab", "nodegrabberRender",
        "nodegrabberStrength", "nodegrabberPadGrab", "nodegrabberPadMode",
        "toggleWalkingMode", "dropPlayerAtCamera", "dropPlayerAtCameraNoReset",
        "switch_next_vehicle", "switch_previous_vehicle",
        "toggle_slow_motion", "slower_motion", "faster_motion",
        "recover_vehicle_alt", "recover_to_last_road",
        "reset_physics", "reset_all_physics", "reload_vehicle",
    }, true)
    if state == "COUNTDOWN" or M.teleportPending or M.session.kickoffFrozen or
        (tonumber(M.session.goalResetSecondsLeft) or 0) > 0 or M.respawnLockedUntilMs then
        restrictions:addAll({ "recover_vehicle" }, true)
    end
end

local function onBJRequestCurrentVehicleReset(req, resetType)
    if not M.session or not selfParticipant() then return end
    if M.session.state == "COUNTDOWN" then req.state = false; return end
    if M.session.state ~= "PLAY" then return end
    local reset = beamjoy_inputs.RESET
    if M.teleportPending or M.respawnLockedUntilMs or M.session.kickoffFrozen or
        (tonumber(M.session.goalResetSecondsLeft) or 0) > 0 or
        (resetType ~= reset.RECOVER and resetType ~= reset.REPAIR and
            resetType ~= reset.FLIP_UPRIGHT) then
        req.state = false
    end
end

--- Escort-style penalty applies only to the participant's own car, never to the football prop.
local function onVehicleResetted(vid)
    if M.goalTeleportVid == vid and M.goalTeleportEpoch and M.goalTeleportEpoch > 1 and
        M.goalTeleportUntilMs and GetCurrentTimeMillis() < M.goalTeleportUntilMs and
        M.session and M.session.state == "PLAY" then
        -- This may arrive after setVehiclePositionRotation returns. Defer until every shared reset
        -- hook has had a chance to install its reason, then remove only generic respawn protection.
        local epoch, session = M.goalTeleportEpoch, M.session
        async.delayTask(function()
            if M.goalTeleportVid == vid and M.goalTeleportEpoch == epoch and M.session == session and
                not (M.respawnVid == vid and M.respawnLockedUntilMs) then
                clearSharedRespawnProtection(vid, true)
            end
        end, 0, "footballGoalTeleportRespawnHook-" .. vid)
        return
    end
    if not M.session or M.session.state ~= "PLAY" or not selfParticipant() or M.placingTeamSpawn then return end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own or own.vid ~= vid or not own.veh or own.veh.jbeam == beamjoy_vehicles.WALKING or
        own.type == beamjoy_vehicles.TYPES.PROP then return end
    if vid == M.ignoreResetVid and M.ignoreResetUntilMs and
        GetCurrentTimeMillis() < M.ignoreResetUntilMs then return end
    if M.teleportPending or M.session.kickoffFrozen or
        (tonumber(M.session.goalResetSecondsLeft) or 0) > 0 then return end

    local freezeSec = math.clamp(math.floor(tonumber(M.session.settings and
        M.session.settings.respawnFreezeSec) or 2), 0, 15)
    if freezeSec == 0 then
        if M.respawnVid then clearRespawnLock() end
        -- Run after all onVehicleResetted hooks, including the shared vehicle handler.
        local session = M.session
        async.delayTask(function()
            if M.session == session then
                clearSharedRespawnProtection(vid, true)
            end
        end, 0, "footballRespawnZero-" .. vid)
        return
    end
    if M.respawnVid and M.respawnVid ~= vid then clearRespawnLock() end
    M.respawnVid = vid
    M.respawnLockedUntilMs = GetCurrentTimeMillis() + freezeSec * 1000
    M.lastRespawnSeconds = nil
    beamjoy_vehicles.setFreeze(vid, true)
    beamjoy_vehicles.setGhostReason(vid, "footballRespawn", true)
    async.removeTask("ghostFootballRespawnForce-" .. vid)
    extensions.hook("onBJScenarioChanged")
    pushHud(M.session)
end

local function onSlowUpdate()
    local session = M.session
    if M.spawnQueueForced then
        flushSpawnQueue()
        if not (session and session.state == "COUNTDOWN") then restoreSpawnQueue() end
    end
    if session and session.state == "PLAY" then ensureBall(session) end
end

local function onInit()
    beamjoy_communications.addHandler("footballSessionUpdate", onSessionUpdate)
    beamjoy_communications.addHandler("footballSessionTick", onSessionTick)
    beamjoy_communications.addHandler("footballSessionRemoved", onSessionRemoved)
    beamjoy_communications.addHandler("footballBallReplace", onBallReplace)
    beamjoy_communications.addHandler("footballGoalsLeaderboard", function(data)
        beamjoy_communications_ui.send("BJFootballGoalsLeaderboard", data or {})
    end)
    beamjoy_communications_ui.addHandler("BJFootballHudRequest", function() pushHud(M.session) end)
    beamjoy_communications_ui.addHandler("BJFootballGoalsLeaderboardRequest", function(page)
        beamjoy_communications.send("footballGoalsLeaderboardRequest", page)
    end)
end

--- Leaving the server / unloading : never leave a spawned ball or a frozen car behind.
local function onServerLeave()
    cleanupAll("server leave")
end

M.onInit = onInit
M.onUpdate = onUpdate
M.onSlowUpdate = onSlowUpdate
M.onServerLeave = onServerLeave
M.onBJRequestRestrictions = onBJRequestRestrictions
M.onBJRequestCurrentVehicleReset = onBJRequestCurrentVehicleReset
M.onVehicleResetted = onVehicleResetted

M.selfParticipant = selfParticipant
M.onSessionUpdate = onSessionUpdate
M.onSessionRemoved = onSessionRemoved
M.onBallReplace = onBallReplace
M.goalCrossed = goalCrossed
M.probeOutOfBounds = probeOutOfBounds
M.applyTeamColor = applyTeamColor
M.restoreTeamColor = restoreTeamColor
M.cleanupAll = cleanupAll
M.cleanupMatchBalls = cleanupMatchBalls
M.trackMatchBall = trackMatchBall

return M
