-- === FILE: BeamJoyClient/lua/ge/extensions/beamjoy/escortRunner.lua ===
--- Live Escort-round runtime: receives session state from services/escortGrid.lua and drives
--- local gameplay mechanics (cargo speed/distance reporting, route-mode finish-area detection,
--- per-role respawn penalty, camera/freeze during countdown).
---
--- Two win conditions, both decided server-side (session.settings.winCondition) :
---   * "timed" (default, "Chase Clock") — no finish at all : the cargo wins by surviving the
---     round clock, interception by detonating it.
---   * "route" — the session carries `finish = { pos = vec3, radius = number }` (the arena's
---     manual finish point, or one resolved from its race) and the cargo wins by reaching it,
---     reported by this file's own checkFinishCrossed.
--- No checkpoints and no gates in either mode : route mode is only "drive into the finish radius".
---
--- Roles & responsibilities:
---   * cargo (one delivery member) — reports speed & nearest-interceptor distance at ~2 Hz via
---     escortCargoUpdate ; the server owns every consequence (hold window, detonation, round clock).
---     Recovery is not special-cased : like every other role it may only use BeamNG's native
---     "Recover Vehicle" action (recover_vehicle, the Repair/Rewind bind) plus the pause-rail /
---     ESC-menu repairVehicleHere (Repair) and flipVehicleUpright (Flip) buttons ; every other
---     recover/reset/reload type is blocked outright (see onBJRequestRestrictions and
---     onBJRequestCurrentVehicleReset). An outright vehicle destruction is still an interception
---     win and is reported immediately via escortCargoDestroyed, a distinct win reason from the
---     speed timeout.
---   * delivery (non-cargo) — free drive, gated resets per session.settings.deliveryRespawn*
---   * interception — free drive, gated resets per session.settings.interceptionRespawn*
--- One reset policy for every role in ESCORT : recover_vehicle (Rewind), repairVehicleHere (Repair)
--- and flipVehicleUpright (Flip) are the only allowed actions, everything else is denied.
--- All resets go through escortRespawnTick so the server can track respawnCount and eliminate
--- participants past the configured respawn limit.
---
--- 2.0 port notes :
---   * same hook names as 1.10.7 : onBJRequestRestrictions(restrictions),
---     onBJRequestCurrentVehicleReset(req, resetType) (2.0's inputs.lua passes a third `mpVeh`
---     argument, unused here), onVehicleResetted(vid), onBJVehicleInstantiated(vid),
---     onBJRequestCanSpawnVehicle(req, model, config, action) — all still fired by 2.0's
---     restrictions.lua / inputs.lua / vehicles.lua.
---   * onBJScenarioChanged is still what re-runs restrictions.lua's update() (see its
---     M.onBJScenarioChanged = update), so the 1.10.7 "recompute restrictions" pattern is kept.
---   * every uiBroadcast call goes through beamjoy_lang.translate(key, englishFallback) : 2.0's
---     uiBroadcast always translates with the key as its own fallback, and the escort locale keys
---     are not ported yet (client locales are a separate stage) — the fallback keeps the HUD
---     readable until then.
---   * escortNametagColor lives here rather than in nametags.lua (2.0 reads
---     beamjoy_derbyRunner.derbyNametagColor from nametags.lua the same way).

local CAMERA_RELEASE_SECONDS = 3
-- how often the cargo reports its own speed and distance to the nearest interceptor, in ms
local CARGO_REPORT_INTERVAL_MS = 500

local M = {
    dependencies = { "beamjoy_escort", "beamjoy_vehicles", "beamjoy_players", "camera" },

    ---@type BJEscortSession?
    session = nil,
    escortStartTimeMs = nil,
    gridReadyTargetMs = nil,
    gridTimeoutTargetMs = nil,
    ---@type integer? GetCurrentTimeMillis domain: when the countdown release-freeze ends, nil if
    ---not currently frozen
    holdReleaseTargetMs = nil,

    -- COUNTDOWN camera-lock/freeze state, same technique as hunterRunner.lua's own
    scenarioLocked = false,
    countdownStartMs = nil,
    countdownTotal = nil,
    countdownHudTargetMs = nil,
    countdownDisplayOnly = false,
    lastSentSeconds = nil,
    selfVehicleConfirmed = false,
    lastWaitingChoosingOwn = nil,
    sentWaitingBroadcast = false,
    cameraReleased = false,
    previousCamera = nil,

    ---@type integer? vid of the local player's own current session vehicle
    myVehicleVid = nil,

    -- cargo-only reporting state
    ---@type integer? GetCurrentTimeMillis of the last escortCargoUpdate sent
    lastCargoReportMs = nil,
    ---@type number? last nearest-interceptor distance reported (kept so the destroy event can send it)
    lastCargoDist = nil,
    ---@type boolean set true when the cargo receives escortCargoDetonated, prevents further reports
    cargoDetonated = false,

    -- route mode (settings.winCondition == "route") finish-area detection state, cargo only
    ---@type boolean set once escortCargoFinishCrossed has been sent, prevents repeat reports
    cargoFinishReported = false,

    -- interception-only navigation line to the cargo, drawn by BeamNG's native GPS
    -- (core_groundMarkers, see updateCargoGpsGuidance). True while a route WE installed is up, so a
    -- stale line is cleared exactly once when the round/role stops applying.
    ---@type boolean
    cargoGpsActive = false,

    -- post-respawn freeze/ghost state, applied to every role (cargo included)
    ---@type integer? GetCurrentTimeMillis domain: freeze ends at this time after a respawn
    respawnLockedUntilMs = nil,
    eliminatedVehicleVids = {},
    escortFrozenVehicleVids = {},

    ---@type boolean whether THIS client has forced BeamMP's native spawn-queue on for the countdown
    spawnQueueForced = false,
    previousSpawnQueueSetting = nil,

    lastHudPushMs = nil,

    ---@type table? last BJEscortInfo payload, kept so the results panel can still be opened from the
    ---results notice after the server removed the session (mirrors derbyRunner's lastDerbyInfoPayload)
    lastInfoPayload = nil,

    ---@type BJEscortSession? a session being watched as a pure non-participant
    spectatingSession = nil,

    ---@type table[] last-known open-joinable lobby list, for the remount-gap request-replay
    openSessions = {},
}

--- 2.0's uiBroadcast translates its message key itself, with the key as the fallback ; passing an
--- English fallback as `default` keeps the on-screen text readable until the escort locale keys
--- land (client locales are a separate stage).
---@param key string
---@param fallback string
---@param params table?
---@param color string?
---@param durationSecs number?
local function broadcast(key, fallback, params, color, durationSecs)
    beamjoy_communications_ui.uiBroadcast(beamjoy_lang.translate(key, fallback), params, color, durationSecs)
end

---@return BJEscortParticipant?
local function getSelfParticipant()
    if not M.session then return nil end
    local selfName = MPConfig.getNickname()
    return table.find(M.session.participants, function(p) return p.playerName == selfName end)
end

---@param session BJEscortSession?
---@return BJEscortParticipant?
local function getCargo(session)
    session = session or M.session
    if not session then return nil end
    return table.find(session.participants, function(p) return p.isCargo end)
end

---@return boolean true from COUNTDOWN through ESCORT
local function isEscortLocked()
    return M.session ~= nil and (M.session.state == "COUNTDOWN" or M.session.state == "ESCORT")
end

local function isSelfEliminated()
    local p = getSelfParticipant()
    return M.session ~= nil and M.session.state == "ESCORT" and p ~= nil and p.eliminated == true
end

local function acquireEscortFreeze(vid)
    local veh = beamjoy_vehicles.getVehicle(vid, true)
    if not veh or not veh.isLocal then return false end
    if M.escortFrozenVehicleVids[vid] then return true end
    if veh.veh.froze == "1" then return false end
    M.escortFrozenVehicleVids[vid] = true
    beamjoy_vehicles.setFreeze(vid, true)
    return true
end

local function releaseEscortFreeze(vid)
    if not M.escortFrozenVehicleVids[vid] then return false end
    M.escortFrozenVehicleVids[vid] = nil
    beamjoy_vehicles.setFreeze(vid, false)
    return true
end

local function applyElimination(vid)
    if not isSelfEliminated() then return end
    local myVeh = vid and beamjoy_vehicles.getVehicle(vid, true) or beamjoy_vehicles.getCurrentOwn()
    if not myVeh or not myVeh.isLocal then return end
    if not M.eliminatedVehicleVids[myVeh.vid] then
        M.eliminatedVehicleVids[myVeh.vid] = true
        beamjoy_vehicles.setGhostReason(myVeh.vid, "escortEliminated", true)
    end
    acquireEscortFreeze(myVeh.vid)
end

local function flushSpawnQueue()
    pcall(function() MPVehicleGE.applyQueuedEvents() end)
end

local function restoreSpawnQueue()
    if not M.spawnQueueForced then return end
    M.spawnQueueForced = false
    settings.setValue("enableSpawnQueue", M.previousSpawnQueueSetting == true)
    M.previousSpawnQueueSetting = nil
end

--- the vehicle pool currently applicable to the local player, if any: cargo pool for the cargo,
--- delivery pool for the rest of delivery, interception pool for interception. nil in LOBBY or
--- if no pool restriction is set for that role.
---@return BJVehiclePresetEntry[]? pool, string? label
local function activeVehiclePool()
    if not M.session then return nil end
    local p = getSelfParticipant()
    if not p or not p.team then return nil end
    local s = M.session.settings
    if p.isCargo then return s.cargoVehiclePool, s.cargoVehicleLabel end
    if p.team == "delivery" then return s.deliveryVehiclePool, s.deliveryVehicleLabel end
    return s.interceptionVehiclePool, s.interceptionVehicleLabel
end

---@param veh NGVehicle
---@param pool {model: string, parts: table}[]
---@return boolean
local function vehicleMatchesPool(veh, pool)
    local full = beamjoy_vehicles.getFullConfig(veh)
    if not full then return false end
    return table.find(pool, function(v)
        return v.model == full.model and v.parts ~= nil and table.deepcompare(full.parts or {}, v.parts)
    end) ~= nil
end

---@param model string
---@return boolean
local function modelAvailableLocally(model)
    local configs = beamjoy_vehicles.getAllVehicleConfigs(nil, { trailers = true, props = true })
    return configs[model] ~= nil
end

---@param pool {model: string, config: string, label: string, parts: table}[]
---@return boolean
local function forceRandomPoolVehicle(pool)
    local available = table.filter(pool, function(v) return modelAvailableLocally(v.model) end)
    if #available == 0 then return false end
    local entry = available[math.random(#available)]
    local pos
    local currVeh = beamjoy_vehicles.getCurrent()
    if currVeh and camera.getCamera() ~= camera.CAMERAS.FREE then
        pos = beamjoy_vehicles.getVehiclePositionRotation(currVeh.veh)
    else
        pos = camera.getPositionRotation(false)
    end
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    if myVeh then beamjoy_vehicles.deleteCurrentOwnVehicle() end
    local newVeh = core_vehicles.spawnNewVehicle(entry.model, { pos = pos, config = entry.config })
    if newVeh then
        be:enterVehicle(0, newVeh)
        if camera.getCamera() == camera.CAMERAS.FREE then camera.toggleFreeCam() end
        return true
    end
    return false
end

local function confirmOwnVehicle(sessionId)
    M.selfVehicleConfirmed = true
    beamjoy_communications.send("escortVehicleConfirmed", sessionId)
end

---@param req RequestAuthorization
---@param model string
---@param config string?
---@param action ("spawn"|"replace"|"clone")?
local function onBJRequestCanSpawnVehicle(req, model, config, action)
    if isSelfEliminated() then req.state = false; return end
    local pool = activeVehiclePool()
    if pool then
        local allowed = table.find(pool, function(v) return v.model == model and v.config == config end) ~= nil
        if not allowed then req.state = false; return end
    end
    if not isEscortLocked() then return end
    -- COUNTDOWN steering may open the native vehicle picker after removing an incompatible car.
    -- The picker filters tiles through this hook using action="replace"; let that required
    -- selection through until the newly instantiated vehicle is confirmed. activeVehiclePool above
    -- still rejects models/configs outside the participant's role pool, and all later checks remain
    -- in force (notably clone denial). Never relax the lock during ESCORT or after confirmation.
    if M.session.state == "COUNTDOWN" and not M.selfVehicleConfirmed and action ~= "clone" then return end
    if action == "clone" then req.state = false; return end
    if action == "spawn" then
        local myVeh = beamjoy_vehicles.getCurrentOwn()
        if myVeh and myVeh.veh.jbeam ~= beamjoy_vehicles.WALKING then req.state = false end
    end
    if action == "replace" then req.state = false end
end

---@return string[]
local function escortBlockedCameras()
    return { camera.CAMERAS.BIG_MAP, camera.CAMERAS.FREE, camera.CAMERAS.CINEMATIC, camera.CAMERAS.STEADYCAM }
end

local function restorePreviousCamera()
    camera.stopForcedCameras()
    if not M.previousCamera then return end
    if not beamjoy_vehicles.getCurrentOwn() then return end
    local nonVehicleCameras = { camera.CAMERAS.FREE, camera.CAMERAS.BIG_MAP,
        camera.CAMERAS.CINEMATIC, camera.CAMERAS.STEADYCAM }
    local target = table.includes(nonVehicleCameras, M.previousCamera) and camera.CAMERAS.ORBIT or M.previousCamera
    camera.setCamera(target)
    camera.resetCamera()
    M.previousCamera = nil
end

local function unlockScenario()
    if not M.scenarioLocked then return end
    M.scenarioLocked = false
    M.cameraReleased = false
    M.countdownDisplayOnly = false
    M.countdownStartMs = nil
    restorePreviousCamera()
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    if myVeh then releaseEscortFreeze(myVeh.vid) end
    extensions.hook("onBJScenarioChanged")
end

local function releaseScenarioLock()
    unlockScenario()
    beamjoy_communications_ui.send("BJEscortCountdown", { active = false })
end

-- forward declarations : clearEscortState/onSessionUpdate below use these, the actual definitions
-- live further down next to the rest of the interception navigation-line code
local setCargoGpsPath, updateCargoGpsGuidance

---@return boolean
local function clearEscortState()
    local had = M.session ~= nil
    if not had then
        -- A leave/unload can happen after Escort already ended (or before it ever started).
        -- Only clear transient Escort bookkeeping; do not touch vehicle or scenario ownership.
        M.eliminatedVehicleVids = {}
        M.escortFrozenVehicleVids = {}
        return false
    end
    M.session = nil
    M.escortStartTimeMs = nil
    M.gridReadyTargetMs = nil
    M.gridTimeoutTargetMs = nil
    M.countdownHudTargetMs = nil
    M.holdReleaseTargetMs = nil
    async.removeTask("BJEscortReleaseFreeze")
    M.selfVehicleConfirmed = false
    M.myVehicleVid = nil
    M.lastCargoReportMs = nil
    M.lastCargoDist = nil
    M.cargoDetonated = false
    M.cargoFinishReported = false
    M.respawnLockedUntilMs = nil
    for vid in pairs(M.eliminatedVehicleVids) do
        beamjoy_vehicles.setGhostReason(vid, "escortEliminated", false)
        releaseEscortFreeze(vid)
    end
    M.eliminatedVehicleVids = {}
    -- drop the interception navigation line : a finished round / a left session has no cargo to
    -- drive to any more
    M.cargoGpsActive = false
    setCargoGpsPath(nil)
    restoreSpawnQueue()
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    if myVeh then
        -- clear only Escort-owned ghost reasons when the round ends or the player leaves
        beamjoy_vehicles.setGhostReason(myVeh.vid, "escort", false)
        beamjoy_vehicles.setGhostReason(myVeh.vid, "escortRespawn", false)
        beamjoy_vehicles.setGhostReason(myVeh.vid, "escortEliminated", false)
        releaseEscortFreeze(myVeh.vid)
    end
    M.escortFrozenVehicleVids = {}
    releaseScenarioLock()
    camera.stopForcedCameras()
    camera.unblockCameras()
    return had
end

---@param playerID integer
---@return BJEscortParticipant?
local function findParticipantByID(session, playerID)
    for _, p in ipairs(session.participants) do
        if p.playerID == playerID then return p end
    end
end

---@param session BJEscortSession
---@return number? km/h, number? distance to nearest interceptor (meters)
local function computeCargoReport(session)
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    if not myVeh then return nil, nil end
    local vel = myVeh.veh:getVelocity()
    local speedKmh = vel:length() * 3.6
    local cargoPos = beamjoy_vehicles.getVehiclePositionRotation(myVeh.veh)
    local nearest = math.huge
    local selfName = MPConfig.getNickname()
    for _, v in ipairs(beamjoy_vehicles.vehicles:values()) do
        if v.ownerName ~= selfName and v.veh then
            local interceptor = table.find(session.participants, function(p)
                return p.playerName == v.ownerName and p.team == "interception" and not p.eliminated
            end)
            if interceptor then
                local p = beamjoy_vehicles.getVehiclePositionRotation(v.veh)
                if p then
                    local d = cargoPos:distance(p)
                    if d < nearest then nearest = d end
                end
            end
        end
    end
    return speedKmh, (nearest == math.huge) and -1 or nearest
end

--- Cargo-only: push speed + nearest-interceptor distance at ~2 Hz. This is the single data source
--- for the server's "Chase Clock" rules : the hold window only arms while the reported distance is
--- inside settings.overtimeDistanceM, and the detonation countdown only runs inside that window.
--- computeCargoReport returns -1 for the distance when no interceptor is visible at all.
local function maybeReportCargoStatus()
    if not M.session or M.session.state ~= "ESCORT" then return end
    local p = getSelfParticipant()
    if not p or not p.isCargo or p.eliminated or M.cargoDetonated then return end
    local now = GetCurrentTimeMillis()
    if M.lastCargoReportMs and now - M.lastCargoReportMs < CARGO_REPORT_INTERVAL_MS then return end
    M.lastCargoReportMs = now
    local speed, dist = computeCargoReport(M.session)
    if speed then
        -- Kept so escortCargoDestroyed can report the last known nearest-interceptor distance.
        M.lastCargoDist = dist
        beamjoy_communications.send("escortCargoUpdate", M.session.id, speed, dist or -1)
    end
end

--- Route mode only : the local cargo's client reports that its vehicle just reached the arena's
--- finish area (the server owns every consequence — an uncontested finish wins the round outright,
--- a contested one opens the overtime window instead, see escortGrid.lua's own
--- escortCargoFinishCrossed). Stateless : a plain distance test against session.finish, sent once
--- per round via cargoFinishReported.
local function checkFinishCrossed()
    if not M.session or M.session.state ~= "ESCORT" then return end
    if M.session.settings.winCondition ~= "route" then return end
    if M.cargoFinishReported or M.cargoDetonated then return end
    local p = getSelfParticipant()
    if not p or not p.isCargo or p.eliminated then return end
    local finish = M.session.finish
    if not finish or not finish.pos then return end
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    if not myVeh or not myVeh.veh then return end
    local vPos = beamjoy_vehicles.getVehiclePositionRotation(myVeh.veh)
    if not vPos then return end
    local target = vec3(finish.pos.x, finish.pos.y, finish.pos.z)
    local dist = vPos:distance(target)
    if dist <= (finish.radius or 0) then
        M.cargoFinishReported = true
        beamjoy_communications.send("escortCargoFinishCrossed", M.session.id)
    end
end

--- Native GPS (core_groundMarkers) color set for the interception team's route to the cargo : red,
--- matching the interception nametag color. The line color is per-route (setPath's options) but the
--- floating arrows come from the GPS's active color set, so a set of our own is switched in for the
--- single setPath call and the previous one put back — same technique as hunterRunner's setColoredGps.
local INTERCEPTION_GPS_COLORS = { decals = { 1, 0.12, 0.08 }, arrows = { 0.85, 0.1, 0.06 } }

--- core_groundMarkers.setPath in the interception red, or a plain setPath(nil) reset when `pos` is
--- nil. Silent no-op when the game's ground-marker extension isn't available.
---@param pos vec3?
function setCargoGpsPath(pos)
    local gm = extensions.core_groundMarkers
    if not gm then return end
    local swapped, previous = false, nil
    if pos and gm.colorSets then
        gm.colorSets.bjEscort = INTERCEPTION_GPS_COLORS
        previous = gm.colorSet
        gm.colorSet = "bjEscort"
        swapped = true
    end
    local ok, err = pcall(gm.setPath, pos, swapped and { color = INTERCEPTION_GPS_COLORS.decals } or nil)
    if swapped then gm.colorSet = previous end
    if not ok then LogError("beamjoy_escortRunner: GPS route failed: " .. tostring(err)) end
end

--- Interception-only : draws BeamNG's own navigation line from the local player to the cargo's LIVE
--- position while a round is running. The target moves continuously, so unlike hunterRunner's
--- waypoint routing (re-issued only when the waypoint changes) this is re-issued on every slow tick
--- (~2 Hz, the same cadence as the cargo's own status report). Same vehicle lookup escortMarkers.lua
--- uses for the cargo beacon: session cargo participant -> replicated vehicle by owner name. While
--- the cargo's car isn't replicated yet there is simply no line (no crash, no stale guess), and the
--- line is dropped as soon as the round ends, the player stops being interception, or the cargo dies.
function updateCargoGpsGuidance()
    local session = M.session
    local participant = session and getSelfParticipant() or nil
    local active = session and session.state == "ESCORT" and
        participant and participant.team == "interception" and not participant.eliminated
    local cargo = active and getCargo(session) or nil
    if cargo and not cargo.eliminated then
        local mpVeh = beamjoy_vehicles.vehicles:find(function(v) return v.ownerName == cargo.playerName end)
        local pos = mpVeh and mpVeh.veh and beamjoy_vehicles.getVehiclePositionRotation(mpVeh.veh)
        if pos then
            M.cargoGpsActive = true
            setCargoGpsPath(pos)
            return
        end
    end
    if M.cargoGpsActive then
        M.cargoGpsActive = false
        setCargoGpsPath(nil)
    end
end

--- Returns the total player capacity of a session's frozen arena snapshot. Used by both
--- the participant status and the spectator status so the lobby can show "joined X/Y"
--- without needing a second cache request (the arena info is map-wide, but a finished
--- session may keep running on the same map while a new one is being set up).
---@param session BJEscortSession?
---@return integer
local function maxParticipantsOf(session)
    local arena = session and session.arenaSnapshot
    if not arena then return 0 end
    return #(arena.deliverySpawns or {}) + #(arena.interceptionSpawns or {})
end

---@param session BJEscortSession
local function pushSessionStatus_impl(session)
    local participant = getSelfParticipant()
    if not session or not participant then
        return beamjoy_communications_ui.send("BJEscortSessionStatus", nil)
    end
    local starter = findParticipantByID(session, session.starterID)
    beamjoy_communications_ui.send("BJEscortSessionStatus", {
        id = session.id,
        state = session.state,
        spectating = false,
        participantCount = #session.participants,
        maxParticipants = maxParticipantsOf(session),
        participants = table.map(session.participants, function(p)
            return {
                playerID = p.playerID,
                playerName = p.playerName,
                displayName = p.displayName,
                ready = p.ready,
                team = p.team,
                isCargo = p.isCargo,
                vehicleModel = p.vehicleModel,
                respawnCount = p.respawnCount,
                eliminated = p.eliminated,
            }
        end),
        team = participant.team,
        isCargo = participant.isCargo,
        ready = participant.ready,
        isStarter = starter and starter.playerName == participant.playerName,
        winner = session.winner,
        winReason = session.winReason,
        settings = {
            minSpeed = session.settings.minSpeed,
            speedTimeoutSec = session.settings.speedTimeoutSec,
            teamAssignMode = session.settings.teamAssignMode,
            cargoVehicleLabel = session.settings.cargoVehicleLabel,
            deliveryVehicleLabel = session.settings.deliveryVehicleLabel,
            interceptionVehicleLabel = session.settings.interceptionVehicleLabel,
            randomizeVehiclePool = session.settings.randomizeVehiclePool,
            deliveryRespawnEnabled = session.settings.deliveryRespawnEnabled,
            deliveryRespawnDelaySec = session.settings.deliveryRespawnDelaySec,
            deliveryRespawnLimit = session.settings.deliveryRespawnLimit,
            interceptionRespawnEnabled = session.settings.interceptionRespawnEnabled,
            interceptionRespawnDelaySec = session.settings.interceptionRespawnDelaySec,
            interceptionRespawnLimit = session.settings.interceptionRespawnLimit,
            overtimeDistanceM = session.settings.overtimeDistanceM,
            overtimeDurationSec = session.settings.overtimeDurationSec,
            vehicleConfirmTimeout = session.settings.vehicleConfirmTimeout,
            roundDurationSec = session.settings.roundDurationSec,
        },
        gridReadySecondsLeft = M.gridReadyTargetMs and
            math.max(0, math.ceil((M.gridReadyTargetMs - GetCurrentTimeMillis()) / 1000)) or nil,
        gridTimeoutSecondsLeft = M.gridTimeoutTargetMs and
            math.max(0, math.ceil((M.gridTimeoutTargetMs - GetCurrentTimeMillis()) / 1000)) or nil,
        -- present in the incoming payload : buildBasePayload (services/escortGrid.lua) sets
        -- roundSecondsLeft at the top level while in ESCORT with a round deadline (timed mode)
        roundSecondsLeft = session.roundSecondsLeft,
    })
end

local function pushSessionStatus()
    if not M.session then
        return beamjoy_communications_ui.send("BJEscortSessionStatus", nil)
    end
    pushSessionStatus_impl(M.session)
end

local lastGridReadySec, lastGridTimeoutSec = nil, nil
local function updateGridCountdown()
    if not (M.gridReadyTargetMs or M.gridTimeoutTargetMs) then return end
    local readySec = M.gridReadyTargetMs and
        math.max(0, math.ceil((M.gridReadyTargetMs - GetCurrentTimeMillis()) / 1000)) or nil
    local timeoutSec = M.gridTimeoutTargetMs and
        math.max(0, math.ceil((M.gridTimeoutTargetMs - GetCurrentTimeMillis()) / 1000)) or nil
    if readySec ~= lastGridReadySec or timeoutSec ~= lastGridTimeoutSec then
        lastGridReadySec, lastGridTimeoutSec = readySec, timeoutSec
        pushSessionStatus()
    end
end

local function pushOpenSessions()
    beamjoy_communications_ui.send("BJEscortOpenSessions", M.openSessions or {})
end

---@param list table[]
local function onSessionsList(list)
    local previousIds = table.map(M.openSessions or {}, function(s) return s.id end)
    local selfName = MPConfig.getNickname()
    table.forEach(list, function(s)
        if not table.includes(previousIds, s.id) and s.starterName ~= selfName then
            if beamjoy_notices then beamjoy_notices.announce("escort", s) end
        end
    end)
    M.openSessions = list
    pushOpenSessions()
end

local function pushHud()
    local session = M.session or M.spectatingSession
    if not session then
        return beamjoy_communications_ui.send("BJEscortHud", { active = false })
    end
    if session.state == "FINISHED" then
        -- show the round result in the HUD (winner + machine-readable reason)
        return beamjoy_communications_ui.send("BJEscortHud", {
              active = true, state = "FINISHED", id = session.id,
              winner = session.winner, winReason = session.winReason,
        })
    end
    if session.state == "LOBBY" or session.state == "COUNTDOWN" then
        local readyCount = 0
        for _, p in ipairs(session.participants) do
            if p.ready then readyCount = readyCount + 1 end
        end
        local countdownSecondsLeft = nil
        if session.state == "COUNTDOWN" and M.countdownHudTargetMs then
            countdownSecondsLeft = math.max(0,
                math.ceil((M.countdownHudTargetMs - GetCurrentTimeMillis()) / 1000))
        end
        local participant = M.session and getSelfParticipant() or nil
        return beamjoy_communications_ui.send("BJEscortHud", {
            active = true, state = session.state,
            readyCount = readyCount, participantCount = #session.participants,
            countdownSecondsLeft = countdownSecondsLeft,
            role = participant and (participant.isCargo and "cargo" or participant.team) or nil,
        })
    end
    if session.state ~= "ESCORT" then
        return beamjoy_communications_ui.send("BJEscortHud", { active = false })
    end
    local participant = M.session and getSelfParticipant() or nil
    local cargo = getCargo(session)
    local cargoSpeedKmh = cargo and cargo.cargoSpeedKmh or 0
    -- this client's own vehicle, reused for both the interception distance and (when the local
    -- player is the cargo) the live speed readout below
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    -- For interception: distance from THIS client's own vehicle to the cargo's own vehicle.
    -- Only computed for actual interception participants — spectators and cargo itself don't
    -- need it and shouldn't pay the cost of a second vehicle lookup every HUD tick.
    local myDistToCargo
    if participant and participant.team == "interception" and not participant.eliminated and cargo then
        local cargoVeh = beamjoy_vehicles.vehicles:find(function(v) return v.ownerName == cargo.playerName end)
        if myVeh and cargoVeh and cargoVeh.veh then
            local myPos = beamjoy_vehicles.getVehiclePositionRotation(myVeh.veh)
            local cargoPos = beamjoy_vehicles.getVehiclePositionRotation(cargoVeh.veh)
            if myPos and cargoPos then
                myDistToCargo = myPos:distance(cargoPos)
            end
        end
    end
    local elapsedMs = session.escortElapsedMs or 0
    if M.session and M.escortStartTimeMs then
        elapsedMs = GetCurrentTimeMillis() - M.escortStartTimeMs
    end
    -- remaining seconds of the current approach window (nil while no interceptor is close enough
    -- to arm it), straight from the server payload
    local overtimeSecondsLeft = session.overtimeSecondsLeft
    -- cargo's own view of low-speed state (mirror of server logic) and, crucially, its own live
    -- speed : the server only echoes cargoSpeedKmh back at 1 Hz (see escortGrid.lua's
    -- onSlowUpdate), so reading the echoed value here would leave the HUD frozen between pushes
    -- (and stuck at 0 right after the round starts, which is what players actually see).
    -- The low-speed rule is proximity-INDEPENDENT (anti-camp), so the warning mirrors that too:
    -- below minSpeed means "about to detonate" whether or not an interceptor is nearby.
    local cargoSpeedLow = false
    if participant and participant.isCargo then
        if myVeh then
            cargoSpeedKmh = myVeh.veh:getVelocity():length() * 3.6
        end
        cargoSpeedLow = cargoSpeedKmh < (session.settings.minSpeed or 30)
    end
    beamjoy_communications_ui.send("BJEscortHud", {
        active = true,
        state = session.state,
        escortElapsedMs = elapsedMs,
        role = participant and (participant.isCargo and "cargo" or participant.team) or nil,
        team = participant and participant.team or nil,
        isCargo = participant and participant.isCargo or false,
          eliminated = participant and participant.eliminated == true or false,
        cargoName = cargo and cargo.playerName or nil,
        cargoDisplayName = cargo and cargo.displayName or nil,
        -- spectator HUD banner ("watching <cargo>") : the UI derives the same value from
        -- cargoDisplayName when it has no role, this field makes the payload self-describing
        spectatingCargoName = (not participant) and (cargo and cargo.displayName) or nil,
        cargoSpeedKmh = cargoSpeedKmh,
        cargoMinSpeed = session.settings.minSpeed,
        cargoSpeedLow = cargoSpeedLow,
        myDistToCargo = myDistToCargo,
        overtimeSecondsLeft = overtimeSecondsLeft,
        roundSecondsLeft = session.roundSecondsLeft,
        winner = session.winner,
        winReason = session.winReason,
    })
end

--- The info panel's results tab (windows/escortInfo/results) : escort has no standings to report,
--- only the winning team and the machine-readable reason the round ended. The winner is a TEAM
--- (delivery / interception), not a player, so the UI translates beamjoy.window.escortHud.role.<team>
--- and beamjoy.window.main.tabs.escort.reason.<winReason>.
--- The last participant payload is kept so the results notice can still open the panel once the
--- server has removed the session, the same way derbyRunner keeps its lastDerbyInfoPayload.
local function pushEscortInfo()
    local session = M.session or M.spectatingSession
    if not session then
        if M.lastInfoPayload then
            beamjoy_communications_ui.send("BJEscortInfo", M.lastInfoPayload)
        end
        return
    end
    if session.state == "LOBBY" or session.state == "COUNTDOWN" then
        -- a new round's lobby / countdown : the previous round's result is no longer "the" result
        M.lastInfoPayload = nil
        return beamjoy_communications_ui.send("BJEscortInfo", { active = false })
    end
    local payload = {
        active = true,
        id = session.id,
        state = session.state,
        -- route arenas carry their race name (beamjoy_escort.route) ; timed "Chase Clock" arenas
        -- have no route at all, so there is no title to show
        title = (beamjoy_escort and beamjoy_escort.route and beamjoy_escort.route.name) or nil,
        winner = session.winner,
        winReason = session.winReason,
    }
    if M.session then M.lastInfoPayload = payload end
    beamjoy_communications_ui.send("BJEscortInfo", payload)
end

--- Pushes the spectator-facing summary to the Activities tab. Kept separate from
--- BJEscortSessionStatus because a spectator has no participant row in the session
--- (getSelfParticipant returns nil) and therefore never produces a normal status.
--- The HUD is pushed too: onSpectateUpdate/onSpectateRemoved used to call pushHud()
--- directly, this is now their single entry point so the Angular panel and the HUD
--- can never disagree about whether spectating is still active.
local function pushSpectateStatus()
    pushHud()
    local session = M.spectatingSession
    if not session then
        return beamjoy_communications_ui.send("BJEscortSpectateStatus", { active = false })
    end
    beamjoy_communications_ui.send("BJEscortSpectateStatus", {
        active = true,
        id = session.id,
        state = session.state,
        winner = session.winner,
        winReason = session.winReason,
        roundSecondsLeft = session.roundSecondsLeft,
        participantCount = #session.participants,
        maxParticipants = maxParticipantsOf(session),
    })
end

---@param session BJEscortSession
local function onSpectateUpdate(session)
    M.spectatingSession = session
    M.countdownHudTargetMs = session.countdownSecondsLeft and
        (GetCurrentTimeMillis() + session.countdownSecondsLeft * 1000) or nil
    if session.state == "ESCORT" and session.escortElapsedMs ~= nil then
        M.escortStartTimeMs = GetCurrentTimeMillis() - session.escortElapsedMs
    else
        M.escortStartTimeMs = nil
    end
    -- spectators mirror nothing local: the HUD reads the server-echoed values (cargo speed,
    -- closest-interceptor distance, approach-window and round clocks) straight from the payload
    pushSpectateStatus()
    extensions.hook("onBJEscortMarkersRefresh")
end

local function onSpectateRemoved(sessionId)
    if M.spectatingSession and M.spectatingSession.id == sessionId then
        M.spectatingSession = nil
        M.escortStartTimeMs = nil
        pushSpectateStatus()
        extensions.hook("onBJEscortMarkersRefresh")
    end
end

---@param session BJEscortSession
local function onSessionUpdate(session)
    local wasInSession = M.session ~= nil
    local wasCountdown = M.session ~= nil and M.session.state == "COUNTDOWN"
    local wasEscort = M.session ~= nil and M.session.state == "ESCORT"
    local wasFinished = M.session ~= nil and M.session.state == "FINISHED"
    M.session = session
    M.countdownHudTargetMs = session.countdownSecondsLeft and
        (GetCurrentTimeMillis() + session.countdownSecondsLeft * 1000) or nil

    if session.state == "LOBBY" and session.joinable and session.gridReadySecondsLeft ~= nil then
        M.gridReadyTargetMs = GetCurrentTimeMillis() + session.gridReadySecondsLeft * 1000
        M.gridTimeoutTargetMs = GetCurrentTimeMillis() + (session.gridTimeoutSecondsLeft or 0) * 1000
    else
        M.gridReadyTargetMs = nil
        M.gridTimeoutTargetMs = nil
    end

    local participant = getSelfParticipant()
    if not participant then
        clearEscortState()
        extensions.hook("onBJScenarioChanged")
        pushHud()
        pushSessionStatus()
        pushEscortInfo()
        extensions.hook("onBJEscortMarkersRefresh")
        return
    end
    if session.state == "ESCORT" and participant.eliminated then
        M.respawnLockedUntilMs = nil
        applyElimination()
        extensions.hook("onBJScenarioChanged")
    end
    pushSessionStatus()

    -- LOBBY entry: steer toward matching vehicle if role-known (rare) or after role assignment,
    -- same as hunter's own LOBBY steering
    if session.state == "LOBBY" and not wasInSession then
        local pool, label = activeVehiclePool()
        if pool then
            local myVeh = beamjoy_vehicles.getCurrentOwn()
            local matches = myVeh ~= nil and vehicleMatchesPool(myVeh.veh, pool)
            if not matches then
                local anyAvailable = table.find(pool, function(v) return modelAvailableLocally(v.model) end) ~= nil
                if anyAvailable then
                    if myVeh then beamjoy_vehicles.deleteCurrentOwnVehicle() end
                    toast.warn(label and string.format("This escort restricts vehicles to: %s. Pick one", label)
                        or "This escort restricts which vehicles can play. Pick one from the vehicle selector", nil, 6)
                    extensions.ui_vehicleSelector_general.openFromPause("pause.vehicleSelector")
                else
                    toast.warn("This escort's allowed vehicles aren't installed on your game. You won't be able to play",
                        nil, 8)
                end
            end
        end
    end

    if session.state == "COUNTDOWN" and not wasCountdown then
        if not M.spawnQueueForced then
            M.spawnQueueForced = true
            M.previousSpawnQueueSetting = settings.getValue("enableSpawnQueue") == true
            settings.setValue("enableSpawnQueue", true)
        end
        flushSpawnQueue()

        beamjoy_communications_ui.closeWindow("config")
        if beamjoy_ui_activityEditor then beamjoy_ui_activityEditor.onClose() end

        M.selfVehicleConfirmed = false

        -- Vehicle-confirm handshake: the client of each participant checks whether their
        -- current vehicle matches their freshly-assigned team's pool, and if not, steers them
        -- into the picker. Same pattern as hunter's own COUNTDOWN block.
        do
            local pool, label = activeVehiclePool()
            local myVeh = beamjoy_vehicles.getCurrentOwn()
            local hasVehicle = myVeh ~= nil and myVeh.veh.jbeam ~= beamjoy_vehicles.WALKING
            local matches = hasVehicle and (not pool or vehicleMatchesPool(myVeh.veh, pool))
            if pool and session.settings.randomizeVehiclePool then
                local anyAvailable = table.find(pool, function(v) return modelAvailableLocally(v.model) end) ~= nil
                if anyAvailable then
                    if forceRandomPoolVehicle(pool) then
                        toast.warn(label and string.format(
                            "Your role for this escort requires: %s. You've been given a random one", label)
                            or "You've been given a random vehicle for this escort", nil, 6)
                        confirmOwnVehicle(session.id)
                    else
                        toast.warn(
                            "Your role's allowed vehicles aren't installed on your game. You won't be able to play",
                            nil, 8)
                    end
                else
                    toast.warn(
                        "Your role's allowed vehicles aren't installed on your game. You won't be able to play",
                        nil, 8)
                end
            elseif matches then
                confirmOwnVehicle(session.id)
            else
                local anyAvailable = not pool or
                    table.find(pool, function(v) return modelAvailableLocally(v.model) end) ~= nil
                if anyAvailable then
                    if hasVehicle then beamjoy_vehicles.deleteCurrentOwnVehicle() end
                    toast.warn(label and string.format(
                        "Your role for this escort requires: %s. Pick one now, the countdown won't start until everyone has",
                        label) or
                        "You need a vehicle for this escort. Pick one now, the countdown won't start until everyone has",
                        nil, 8)
                    extensions.ui_vehicleSelector_general.openFromPause("pause.vehicleSelector")
                else
                    toast.warn(
                        "Your role's allowed vehicles aren't installed on your game. You won't be able to play",
                        nil, 8)
                end
            end
        end

        local myVeh = beamjoy_vehicles.getCurrentOwn()
        if myVeh then
            M.myVehicleVid = myVeh.vid
            if participant.spawnPos then
                beamjoy_vehicles.setVehiclePositionRotation(myVeh.veh,
                    vec3(participant.spawnPos.x, participant.spawnPos.y, participant.spawnPos.z),
                    vec3(participant.spawnDir.x, participant.spawnDir.y, participant.spawnDir.z),
                    vec3(0, 0, 1), { cling = false })
            else
                -- settings.usePredefinedSpawns == false : the server ships no spawnPos on purpose,
                -- the player keeps whatever position they already had
                LogInfo("beamjoy_escortRunner: usePredefinedSpawns off, keeping the current position")
            end
            beamjoy_vehicles.setGhostReason(myVeh.vid, "escort", true)
        end

        M.scenarioLocked = true
        M.cameraReleased = false
        M.countdownDisplayOnly = false
        M.countdownStartMs = nil
        M.countdownTotal = session.settings.countdown
        M.lastSentSeconds = nil
        M.sentWaitingBroadcast = false
        M.lastWaitingChoosingOwn = nil
        M.previousCamera = camera.getCamera()
        if myVeh then
            camera.setCamera(camera.CAMERAS.EXTERNAL)
            camera.blockCameras(table.unpack(escortBlockedCameras()))
            acquireEscortFreeze(myVeh.vid)
        end
        extensions.hook("onBJScenarioChanged")
    end

    if session.state == "COUNTDOWN" and session.countdownTicking and not M.countdownStartMs then
        M.countdownStartMs = GetCurrentTimeMillis()
        M.countdownTotal = session.settings.countdown
        M.lastSentSeconds = nil
    end

    if session.state == "ESCORT" and not wasEscort then
        local myVeh = beamjoy_vehicles.getCurrentOwn()
        local delaySec = 0 -- escort has no per-role start delay; everyone releases together
        if M.scenarioLocked then
            unlockScenario()
            beamjoy_communications_ui.send("BJEscortCountdown", { active = false })
        end
        if myVeh then
            acquireEscortFreeze(myVeh.vid)
        end
        async.delayTask(function()
            if not M.session or M.session.id ~= session.id or M.session.state ~= "ESCORT" then return end
            local currVeh = beamjoy_vehicles.getCurrentOwn()
            if currVeh and not isSelfEliminated() and not M.respawnLockedUntilMs and
                not (M.session and M.session.state == "COUNTDOWN") then
                releaseEscortFreeze(currVeh.vid)
            end
            if M.scenarioLocked then
                unlockScenario()
                beamjoy_communications_ui.send("BJEscortCountdown", { active = false })
            end
            local vid = currVeh and currVeh.vid or (myVeh and myVeh.vid)
            if not vid then return end
            beamjoy_vehicles.setGhostReason(vid, "escort", false, false, false)
            local forceTaskName = "ghostEscortStartForce-" .. vid
            async.removeTask(forceTaskName)
            async.delayTask(function()
                beamjoy_vehicles.setGhostReason(vid, "escort", false, true)
            end, 2000, forceTaskName)
        end, delaySec * 1000, "BJEscortReleaseFreeze")
        M.escortStartTimeMs = GetCurrentTimeMillis()
        M.lastCargoReportMs = nil
        M.cargoDetonated = false
        M.cargoFinishReported = false
        M.respawnLockedUntilMs = nil
        camera.blockCameras(table.unpack(escortBlockedCameras()))
        broadcast("beamjoy.escort.started", "Escort started", nil, "green", 3)
        -- role broadcast
        if participant.isCargo then
            broadcast("beamjoy.escort.cargoRole",
                "You are the cargo. Keep above {minSpeed} km/h", { minSpeed = tostring(session.settings.minSpeed) },
                "orange", 6)
        elseif participant.team == "delivery" then
            broadcast("beamjoy.escort.deliveryRole", "You are a delivery escort. Protect the cargo", nil, "blue", 5)
        elseif participant.team == "interception" then
            broadcast("beamjoy.escort.interceptionRole", "You are interception. Stop the cargo", nil, "red", 5)
        end
    end

    if session.state == "ESCORT" and beamjoy_vehicles.getCurrentOwn() then
        camera.blockCameras(table.unpack(escortBlockedCameras()))
    end

    if session.state == "FINISHED" then
        unlockScenario()
        camera.unblockCameras()
        M.respawnLockedUntilMs = nil
        for vid in pairs(M.escortFrozenVehicleVids) do
            releaseEscortFreeze(vid)
        end
        for vid in pairs(M.eliminatedVehicleVids) do
            beamjoy_vehicles.setGhostReason(vid, "escortEliminated", false)
            releaseEscortFreeze(vid)
        end
        M.eliminatedVehicleVids = {}
        M.escortFrozenVehicleVids = {}
        local myVeh = beamjoy_vehicles.getCurrentOwn()
        if myVeh then
            beamjoy_vehicles.setGhostReason(myVeh.vid, "escort", false)
            beamjoy_vehicles.setGhostReason(myVeh.vid, "escortEliminated", false)
        end
        if not wasFinished then
            beamjoy_communications_ui.send("BJEscortCountdown",
                { active = true, finished = true, winner = session.winner })
            async.delayTask(function()
                beamjoy_communications_ui.send("BJEscortCountdown", { active = false })
            end, 8000, "BJEscortFinishedPopupHide")
            -- a round you played just ended : the notice stack offers its results (windows/notices)
            -- while the HUD's own winner popup above is still on screen. Escort's `winner` is the
            -- winning TEAM, not a player, so the notice names the translated team.
            if beamjoy_notices then
                local team = session.winner
                local winnerLabel = team and
                    beamjoy_lang.translate("beamjoy.window.escortHud.role." .. tostring(team)) or nil
                local title = beamjoy_escort and beamjoy_escort.route and beamjoy_escort.route.name or nil
                beamjoy_notices.results("escort", session.id, winnerLabel, title)
            end
        end
    end

    pushHud()
    pushEscortInfo()
    extensions.hook("onBJEscortMarkersRefresh")
    -- re-evaluate the interception navigation line on every state push : this covers entering
    -- ESCORT (line appears at once) and FINISHED / a role change (line dropped right away) without
    -- waiting for the next slow tick
    updateCargoGpsGuidance()
end

---@param sessionId string
local function onSessionRemoved(sessionId)
    if not M.session or M.session.id ~= sessionId then return end
    clearEscortState()
    extensions.hook("onBJScenarioChanged")
    pushHud()
    pushSessionStatus()
    extensions.hook("onBJEscortMarkersRefresh")
end

local function updateCountdown()
    if not M.scenarioLocked or not M.countdownTotal then return end
    if not M.countdownDisplayOnly then
        local myVeh = beamjoy_vehicles.getCurrentOwn()
        if myVeh then acquireEscortFreeze(myVeh.vid) end
    end
    if not M.countdownStartMs then
        local choosingOwn = not M.selfVehicleConfirmed
        if not M.sentWaitingBroadcast or M.lastWaitingChoosingOwn ~= choosingOwn then
            M.sentWaitingBroadcast = true
            M.lastWaitingChoosingOwn = choosingOwn
            beamjoy_communications_ui.send("BJEscortCountdown",
                { active = true, waiting = not choosingOwn, choosingOwn = choosingOwn })
        end
        return
    end
    local elapsedSec = (GetCurrentTimeMillis() - M.countdownStartMs) / 1000
    local remaining = math.max(0, math.ceil(M.countdownTotal - elapsedSec))
    if remaining ~= M.lastSentSeconds then
        M.lastSentSeconds = remaining
        beamjoy_communications_ui.send("BJEscortCountdown", { active = true, seconds = remaining })
    end
    if not M.cameraReleased and remaining <= CAMERA_RELEASE_SECONDS then
        M.cameraReleased = true
        if camera.getCamera() == camera.CAMERAS.EXTERNAL then
            restorePreviousCamera()
        else
            M.previousCamera = nil
        end
        extensions.hook("onBJScenarioChanged")
    end
end

local function pushCountdown()
    if not M.session or M.session.state ~= "COUNTDOWN" then return end
    if M.countdownStartMs and M.lastSentSeconds ~= nil then
        beamjoy_communications_ui.send("BJEscortCountdown", { active = true, seconds = M.lastSentSeconds })
    elseif M.sentWaitingBroadcast then
        beamjoy_communications_ui.send("BJEscortCountdown",
            { active = true, waiting = not M.lastWaitingChoosingOwn, choosingOwn = M.lastWaitingChoosingOwn })
    end
end

--- The same reset eligibility is used by the action filter and the native reset hook.
local function canEscortReset(participant)
    if not participant or participant.eliminated then return false end
    if M.respawnLockedUntilMs and GetCurrentTimeMillis() < M.respawnLockedUntilMs then return false end
    local s = M.session.settings
    if participant.isCargo then
        local blockDist = tonumber(s.cargoRespawnBlockDistanceM)
        if M.lastCargoDist ~= nil and blockDist ~= nil and
            M.lastCargoDist >= 0 and M.lastCargoDist <= blockDist then return false end
        return s.cargoRespawnLimit == nil or
            (participant.cargoRespawnCount or 0) < s.cargoRespawnLimit
    end
    local enabled, limit
    if participant.team == "delivery" then
        enabled, limit = s.deliveryRespawnEnabled, s.deliveryRespawnLimit
    elseif participant.team == "interception" then
        enabled, limit = s.interceptionRespawnEnabled, s.interceptionRespawnLimit
    end
    return enabled == true and (limit == nil or (participant.respawnCount or 0) < limit)
end

---@param restrictions tablelib<integer, string>
local function onBJRequestRestrictions(restrictions)
    if not M.session then return end
    local participant = getSelfParticipant()
    if not participant then return end

    -- No walking during LOBBY, COUNTDOWN, or ESCORT
    if M.session.state == "LOBBY" or M.session.state == "ESCORT" then
        restrictions:addAll({ "toggleWalkingMode", "dropPlayerAtCamera", "dropPlayerAtCameraNoReset" }, true)
    end

    if not isEscortLocked() then return end

    restrictions:addAll({
        "nodegrabberAction", "nodegrabberGrab", "nodegrabberRender",
        "nodegrabberStrength", "nodegrabberPadGrab", "nodegrabberPadMode",
    }, true)
    restrictions:addAll({ "toggle_slow_motion", "slower_motion", "faster_motion", "pause" }, true)
    restrictions:addAll({ "switch_next_vehicle", "switch_previous_vehicle" }, true)

    -- Reset gating:
    --   * COUNTDOWN: nobody resets (grid frozen)
    --   * ESCORT: everyone (cargo included) may only use recover_vehicle (Rewind), repairVehicleHere
    --     (Repair) and flipVehicleUpright (Flip); every other reset/recover/reload type is blocked
    --     (see below)
    if M.session.state == "COUNTDOWN" then
        restrictions:addAll({
            "recover_vehicle", "recover_vehicle_alt", "recover_to_last_road",
            "reset_physics", "reset_all_physics", "reload_vehicle",
        }, true)
    elseif M.session.state == "ESCORT" then
        -- Only recover_vehicle (BeamNG's "Recover Vehicle", the Repair/Rewind bind), repairVehicleHere
        -- and flipVehicleUpright are allowed; every other reset/recover/reload type is blocked outright.
        restrictions:addAll({
            "recover_vehicle_alt", "recover_to_last_road",
            "reset_physics", "reset_all_physics", "reload_vehicle",
        }, true)

        if not canEscortReset(participant) then
            restrictions:addAll({ "recover_vehicle", "repairVehicleHere", "flipVehicleUpright" }, true)
        end
    end
end

--- ESCORT reset policy: only recover_vehicle (Rewind), repairVehicleHere (Repair) and
--- flipVehicleUpright (Flip) are allowed; anything else that reaches this hook (e.g. the pause-rail
--- recover_to_last_road button) is denied outright.
--- 2.0's inputs.lua fires this as (req, resetType, mpVeh) — the third argument is not needed here.
--- COUNTDOWN is denied outright as well : in 2.0 the pause-menu Repair / Flip tiles reach this hook
--- directly (they bypass the action filter), so the "nobody resets on the frozen grid" rule cannot
--- rely on onBJRequestRestrictions alone — same COUNTDOWN denial as derbyRunner.lua's own hook.
---@param req RequestAuthorization
---@param resetType string
local function onBJRequestCurrentVehicleReset(req, resetType)
    if not M.session then return end
    if M.session.state == "COUNTDOWN" then
        req.state = false
        return
    end
    if M.session.state ~= "ESCORT" then return end
    local RESET = beamjoy_inputs.RESET
    if resetType ~= RESET.RECOVER and resetType ~= RESET.REPAIR and resetType ~= RESET.FLIP_UPRIGHT then
        req.state = false
        return
    end
    local participant = getSelfParticipant()
    if not canEscortReset(participant) then req.state = false end
end

--- Reset handler for every role (cargo included): report to server + apply local freeze for the
--- role's own respawn delay.
---@param vid integer
local function onVehicleResetted(vid)
    if not M.session or M.session.state ~= "ESCORT" then return end
    local p = getSelfParticipant()
    if not p then return end
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    if not myVeh or myVeh.vid ~= vid then return end
    if p.eliminated then applyElimination(); return end

    -- report to server so the respawn counter increments and the limit is enforced (cargo included)
    beamjoy_communications.send("escortRespawnTick", M.session.id)

    -- local freeze / ghost for the configured delay (self-enforced; the server doesn't push this)
    local delaySec
    if p.isCargo then
        delaySec = M.session.settings.cargoRespawnFreezeSec
    elseif p.team == "delivery" then
        delaySec = M.session.settings.deliveryRespawnDelaySec
    else
        delaySec = M.session.settings.interceptionRespawnDelaySec
    end
    if delaySec and delaySec > 0 then
        M.respawnLockedUntilMs = GetCurrentTimeMillis() + delaySec * 1000
        acquireEscortFreeze(vid)
        beamjoy_vehicles.setGhostReason(vid, "escortRespawn", true)
        beamjoy_communications_ui.send("BJEscortCountdown",
            { active = true, mode = "respawn", seconds = math.ceil(delaySec) })
        -- the penalty window itself blocks resets in onBJRequestRestrictions : not a static
        -- setting, so the restriction pass has to be re-run when it starts
        extensions.hook("onBJScenarioChanged")
    end
end

local function updateRespawnLock()
    if not M.respawnLockedUntilMs then return end
    if isSelfEliminated() then
        M.respawnLockedUntilMs = nil
        applyElimination()
        return
    end
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    if myVeh then acquireEscortFreeze(myVeh.vid) end
    local remaining = math.max(0, math.ceil((M.respawnLockedUntilMs - GetCurrentTimeMillis()) / 1000))
    beamjoy_communications_ui.send("BJEscortCountdown", { active = true, mode = "respawn", seconds = remaining })
    if GetCurrentTimeMillis() >= M.respawnLockedUntilMs then
        M.respawnLockedUntilMs = nil
        if myVeh then
            releaseEscortFreeze(myVeh.vid)
            beamjoy_vehicles.setGhostReason(myVeh.vid, "escortRespawn", false, false, false)
            -- the generic "respawn" ghost can also be applied around a reset : clear it as well so
            -- the player is never left intangible after the penalty window ends
            beamjoy_vehicles.setGhostReason(myVeh.vid, "respawn", false)
            local forceTaskName = "escortRespawnGhostForce-" .. myVeh.vid
            async.removeTask(forceTaskName)
            async.delayTask(function()
                beamjoy_vehicles.setGhostReason(myVeh.vid, "escortRespawn", false, true)
            end, 2000, forceTaskName)
        end
        beamjoy_communications_ui.send("BJEscortCountdown", { active = false })
        -- penalty over : resets are allowed again, so restrictions must be recomputed
        extensions.hook("onBJScenarioChanged")
    end
end

---@param vid integer
local function onBJVehicleInstantiated(vid)
    if not M.session then return end
    if M.session.state ~= "COUNTDOWN" and M.session.state ~= "ESCORT" then return end
    local p = getSelfParticipant()
    if not p then return end
    local mpVeh = beamjoy_vehicles.getVehicle(vid, true)
    if not mpVeh or not mpVeh.isLocal then return end

    if M.session.state == "ESCORT" then
        -- mid-round vehicle (re)instantiation — the ordinary reset/recover re-creates the vehicle
        -- too : just re-apply the ghost. Respawn counting happens in onVehicleResetted ->
        -- escortRespawnTick, for cargo and non-cargo alike.
        M.myVehicleVid = vid
        if p.eliminated then
            applyElimination(vid)
            return
        end
        beamjoy_vehicles.setGhostReason(vid, "escort", true)
        beamjoy_vehicles.setGhostReason(vid, "escortRespawn", false)
        beamjoy_vehicles.setGhostReason(vid, "respawn", false)
        -- do not leave the player ghosted until the end of the round : the re-applied "escort"
        -- ghost is only brief spawn protection, released the same forced way as at round start
        local forceTaskName = "escortInstantiateGhostForce-" .. vid
        async.removeTask(forceTaskName)
        async.delayTask(function()
            beamjoy_vehicles.setGhostReason(vid, "escort", false, true)
        end, 2000, forceTaskName)
        return
    end

    -- COUNTDOWN: same treatment as the initial teleport
    M.myVehicleVid = vid
    if p.spawnPos then
        beamjoy_vehicles.setVehiclePositionRotation(mpVeh.veh,
            vec3(p.spawnPos.x, p.spawnPos.y, p.spawnPos.z),
            vec3(p.spawnDir.x, p.spawnDir.y, p.spawnDir.z),
            vec3(0, 0, 1), { cling = false })
    end
    acquireEscortFreeze(vid)
    beamjoy_vehicles.setGhostReason(vid, "escort", true)
    if M.scenarioLocked then
        camera.setCamera(camera.CAMERAS.EXTERNAL)
        camera.blockCameras(table.unpack(escortBlockedCameras()))
    end
    confirmOwnVehicle(M.session.id)
end

---@param vid integer
local function onVehicleDestroyed(vid)
    M.eliminatedVehicleVids[vid] = nil
    M.escortFrozenVehicleVids[vid] = nil
    if vid ~= M.myVehicleVid then return end
    M.myVehicleVid = nil
    if not M.session or M.session.state ~= "ESCORT" then return end
    local p = getSelfParticipant()
    if not p then return end
    if p.isCargo and not p.eliminated then
        -- Explicit "the cargo vehicle was destroyed outright" signal. The server turns it into an
        -- immediate interception win (winReason cargoDestroyed) instead of waiting for the gradual
        -- speed-drop detonation, which would otherwise need speedTimeoutSec of stale 0 km/h first.
        beamjoy_communications.send("escortCargoDestroyed", M.session.id, M.lastCargoDist or -1)
    end
end

---@param sessionId string
---@param cargoPlayerID integer
local function onCargoDetonated(cargoPlayerID)
    local p = getSelfParticipant()
    if not p or not p.isCargo then return end
    M.cargoDetonated = true
    -- the cargo is always THIS client's own vehicle, so the whole "Explode" sequence applies:
    -- velocity kick, body crumpled 0.2 s later, then the actual fire/explosion (same sequence as
    -- beamjoy_vehicles' own explode() helper)
    local myVeh = beamjoy_vehicles.getCurrentOwn()
    if myVeh then
        local vid = myVeh.vid
        myVeh.veh:applyClusterVelocityScaleAdd(myVeh.veh:getRefNodeId(), 1, 0, 0, 3)
        core_jobsystem.create(function(job)
            job.sleep(.2)
            local currVeh = beamjoy_vehicles.getCurrentOwn()
            if currVeh and currVeh.vid == vid then
                currVeh.veh:queueLuaCommand("beamstate.breakAllBreakgroups()")
            end
        end)
        myVeh.veh:queueLuaCommand("fire.explodeVehicle()")
    end
    broadcast("beamjoy.escort.cargoDetonated", "The cargo detonated", nil, "red", 4)
end

local function onCargoDetonatedEvent(cargoPlayerID)
    onCargoDetonated(cargoPlayerID)
end

--- Console entry points
local function startEscort(opts)
    beamjoy_communications.send("escortStart", opts or {})
end

local function joinEscort(sessionId)
    beamjoy_communications.send("escortJoin", sessionId)
end

local function ready(state)
    if not M.session then return LogError("beamjoy_escortRunner: not in an escort session") end
    local becomingReady = state ~= false
    local model
    if becomingReady then
        local veh = beamjoy_vehicles.getCurrentOwn()
        if veh and veh.jbeam ~= beamjoy_vehicles.WALKING then
            model = beamjoy_vehicles.getCurrentConfigDisplayLabel(veh.veh)
        end
    end
    beamjoy_communications.send("escortReady", M.session.id, becomingReady, model)
end

local function leave()
    if not M.session then return end
    beamjoy_communications.send("escortLeave", M.session.id)
end

local function cancel()
    if not M.session then return end
    beamjoy_communications.send("escortCancel", M.session.id)
end

local function spectateSession(sessionId)
    beamjoy_communications.send("escortSpectate", sessionId)
end

local function stopSpectating()
    beamjoy_communications.send("escortStopSpectate")
end

local function onInit()
    beamjoy_communications.addHandler("escortSessionUpdate", M.onSessionUpdate)
    beamjoy_communications.addHandler("escortSessionsList", M.onSessionsList)
    beamjoy_communications.addHandler("escortSessionRemoved", M.onSessionRemoved)
    beamjoy_communications.addHandler("escortSpectateUpdate", M.onSpectateUpdate)
    beamjoy_communications.addHandler("escortSpectateRemoved", M.onSpectateRemoved)
    beamjoy_communications.addHandler("escortCargoDetonated", onCargoDetonatedEvent)

    beamjoy_communications_ui.addHandler("BJEscortStart", M.startEscort)
    beamjoy_communications_ui.addHandler("BJEscortJoin", M.joinEscort)
    beamjoy_communications_ui.addHandler("BJEscortReady", M.ready)
    beamjoy_communications_ui.addHandler("BJEscortLeave", M.leave)
    beamjoy_communications_ui.addHandler("BJEscortCancel", M.cancel)
    beamjoy_communications_ui.addHandler("BJEscortSpectate", M.spectateSession)
    beamjoy_communications_ui.addHandler("BJEscortStopSpectate", M.stopSpectating)
    beamjoy_communications_ui.addHandler("BJEscortSpectateStatusRequest", M.pushSpectateStatus)
    beamjoy_communications_ui.addHandler("BJEscortSessionStatusRequest", M.pushSessionStatus)
    beamjoy_communications_ui.addHandler("BJEscortOpenSessionsRequest", M.pushOpenSessions)
    beamjoy_communications_ui.addHandler("BJEscortCountdownRequest", M.pushCountdown)
    beamjoy_communications_ui.addHandler("BJEscortHudRequest", M.pushHud)
    beamjoy_communications_ui.addHandler("BJEscortInfoRequest", pushEscortInfo)
end

local function onUpdate()
    if M.session and M.session.state == "LOBBY" then
        updateGridCountdown()
    end
    if M.session and M.session.state == "COUNTDOWN" then
        updateCountdown()
    end
    if M.respawnLockedUntilMs then
        updateRespawnLock()
    end
    if isSelfEliminated() then applyElimination() end
    -- gravity/pause re-assertion during locked window (mirrors race/hunter)
    if isEscortLocked() then
        local expectedGravity = beamjoy_environment.data.gravity
        if extensions.core_environment.getGravity() ~= expectedGravity then
            extensions.core_environment.setGravity(expectedGravity)
        end
        if simTimeAuthority.getPause() then
            simTimeAuthority.pause(false)
        elseif simTimeAuthority.get() ~= 1 then
            simTimeAuthority.setInstant(1)
        end
    end
    -- route mode : per-frame finish-area detection by the cargo's own client (the only one that
    -- knows its own live position). Timed mode has no finish area at all.
    if M.session and M.session.state == "ESCORT" and M.session.settings.winCondition == "route" then
        checkFinishCrossed()
    end
    -- cargo speed/distance reporting runs on its own 2 Hz throttle (maybeReportCargoStatus via
    -- onSlowUpdate)
    -- HUD throttle
    local isActive = M.session and (M.session.state == "ESCORT" or M.session.state == "COUNTDOWN"
        or M.session.state == "LOBBY")
    local isSpectating = M.spectatingSession and (M.spectatingSession.state == "ESCORT"
        or M.spectatingSession.state == "COUNTDOWN" or M.spectatingSession.state == "LOBBY")
    if isActive or isSpectating then
        local nowMs = GetCurrentTimeMillis()
        if not M.lastHudPushMs or nowMs - M.lastHudPushMs >= 200 then
            M.lastHudPushMs = nowMs
            pushHud()
        end
    end
end

local function onSlowUpdate()
    if M.session and M.session.state == "ESCORT" then
        maybeReportCargoStatus()
    end
    -- ~2 Hz (same cadence as the cargo report above) : keeps the interception team's navigation
    -- line pinned to the cargo's live position, and clears it once the round stops being ESCORT
    updateCargoGpsGuidance()
    if M.spawnQueueForced then
        flushSpawnQueue()
        if not (M.session and M.session.state == "COUNTDOWN") then restoreSpawnQueue() end
    end
end

--- Escort mode : a participant's nametag is colored by their team — delivery escorts blue,
--- interception red, cargo orange. Same forced-override mechanism as nametags.lua's Infected /
--- Derby branches (2.0 reads this from nametags.lua the same way it reads
--- beamjoy_derbyRunner.derbyNametagColor). A no-op (isParticipant false) whenever there is no
--- active Escort round or this vehicle's owner is not on its participant roster. Colors are freshly
--- allocated BJColor instances on every call: nametags.lua mutates their alpha per frame, so they
--- must never be shared or reused.
---@param mpVeh BJVehicle
---@return boolean isParticipant, BJColor? textColor, BJColor? bgColor
local function escortNametagColor(mpVeh)
    local session = M.session or M.spectatingSession
    if not session or (session.state ~= "COUNTDOWN" and session.state ~= "ESCORT") then return false end
    local participant = table.find(session.participants, function(p) return p.playerName == mpVeh.ownerName end)
    if not participant then return false end
    local textColor
    if participant.isCargo then
        textColor = BJColor(1, .55, .1, 1)
    elseif participant.team == "delivery" then
        textColor = BJColor(.3, .55, 1, 1)
    elseif participant.team == "interception" then
        textColor = BJColor(1, .2, .2, 1)
    else
        return false
    end
    return true, textColor, BJColor(0, 0, 0, .5)
end

--- Leaving the server / unloading the extension / exiting : besides the spawn-queue reset, drop the
--- interception navigation line — it is our own GPS state and the game will not clean it up for us.
local function onLeaveOrUnload()
    clearEscortState()
    extensions.hook("onBJScenarioChanged")
    restoreSpawnQueue()
    M.cargoGpsActive = false
    setCargoGpsPath(nil)
end

M.onInit = onInit
M.onUpdate = onUpdate
M.onSlowUpdate = onSlowUpdate
M.onServerLeave = onLeaveOrUnload
M.onExtensionUnloaded = onLeaveOrUnload
M.onPreExit = onLeaveOrUnload
M.onBJRequestRestrictions = onBJRequestRestrictions
M.onBJRequestCurrentVehicleReset = onBJRequestCurrentVehicleReset
M.onBJRequestCanSpawnVehicle = onBJRequestCanSpawnVehicle
-- the pools this activity hands vehicles from right now : beamjoy/vehicleBuilds.lua shows a hidden
-- shared build of each in the vehicle selector meanwhile. All three role pools are published (not
-- just the local player's) : before roles are assigned any of them may turn out to be yours.
M.onBJActiveVehiclePools = function(pools)
    if not M.session then return end
    local s = M.session.settings
    if s.cargoVehiclePool then table.insert(pools, s.cargoVehiclePool) end
    if s.deliveryVehiclePool then table.insert(pools, s.deliveryVehiclePool) end
    if s.interceptionVehiclePool then table.insert(pools, s.interceptionVehiclePool) end
end
M.onBJVehicleInstantiated = onBJVehicleInstantiated
M.onVehicleResetted = onVehicleResetted
M.onVehicleDestroyed = onVehicleDestroyed
M.isEscortLocked = isEscortLocked

M.onSessionUpdate = onSessionUpdate
M.onSessionsList = onSessionsList
M.onSessionRemoved = onSessionRemoved
M.onSpectateUpdate = onSpectateUpdate
M.onSpectateRemoved = onSpectateRemoved
M.pushSessionStatus = pushSessionStatus
M.pushOpenSessions = pushOpenSessions
M.pushCountdown = pushCountdown
M.pushHud = pushHud
M.pushSpectateStatus = pushSpectateStatus
M.pushEscortInfo = pushEscortInfo

M.startEscort = startEscort
M.joinEscort = joinEscort
M.ready = ready
M.leave = leave
M.cancel = cancel
M.spectateSession = spectateSession
M.stopSpectating = stopSpectating

M.escortNametagColor = escortNametagColor

-- TODO (2.0 port, deliberately deferred — not wired up in this pass) :
--   * context.lua / isGameLocked : beamjoy_context.get() has no escort lock yet ; this file keeps
--     its own isEscortLocked() (exported) until context.lua learns about Escort.
--   * navigation.lua : Escort is not in its RUNNERS list (in-activity detection, activity switching).
--   * mainNav.lua : no activeSection entry for Escort (the Activities tab cannot focus it yet).
--   * vehicles.lua : its local inGame() list (ghosted-non-racers look) does not include
--     beamjoy_escortRunner, so other players' cars may still look ghosted during an escort when
--     Freeroam.GhostNonRacers is on.
--   * windows/notices : escort results now have their own info panel (windows/escortInfo/results,
--     bj-escort-info-results, fed by pushEscortInfo's BJEscortInfo) — accepting the results notice
--     raised below opens it.
--   * props.lua : Escort arenas have no props/prop editor integration yet (derbyEditor's props).
--   * client locales : the "beamjoy.escort.*" locale keys (toasts, HUD broadcast texts, editor
--     labels) and the whole Angular Escort UI (start panel, HUD, countdown, results, editor window)
--     are a separate stage — every broadcast here passes an English fallback for now.

return M
