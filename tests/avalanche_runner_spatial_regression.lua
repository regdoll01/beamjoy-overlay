-- Verifies client routing and geometry contracts with mocked BeamNG APIs.
local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\\\][^/\\\\]+$") or "."
local clientDir = testsDir .. "/../BeamJoyClient/lua/ge/extensions/beamjoy/"
local builderOrigin, prefabOffset, activePrefab, segmentRise = nil, nil, nil, 0
local routeForwardX, routeForwardY = 0, 1
local segmentWidth, propFault, playerVehicleReads = 20, nil, 0
local vec3Calls = 0
local spawnCallsThisBatch = 0
local propQueueReleaseCalls = 0
local propDeleteFailures = 0
local propDeleteCalls = 0
local surfaceReadyAtMs = 400
local clientLogs = {}
local diagnosticSequence = 60
local nowMs = 0
GetCurrentTimeMillis = function() return nowMs end
local movesBuilder, movesTriggers = true, true
local removed, failNextRemove, removeAttempts = {}, false, 0
local failRemoveCount = 0
local mode, filteredActions, restrictionsModule
local uiHandlers, leaveRequests = {}, 0
local returnAcks, cleanupAcks, propReadyReports, stateRequests = {}, {}, {}, 0
local leaveMessages, startReadyReports, finishReports = {}, {}, {}
Table = function()
    local value = {}
    function value:addAll(actions)
        for _, action in ipairs(actions) do self[#self + 1] = action end
    end
    function value:sort() table.sort(self) end
    function value:compare(other)
        if #self ~= #other then return false end
        for i, action in ipairs(self) do if action ~= other[i] then return false end end
        return true
    end
    return value
end
local function expect(label, result)
    assert(result, "FAIL " .. label)
    print("PASS " .. label)
end

getCurrentLevelIdentifier = function() return "west_coast_usa" end
jsonReadFile = function()
    local startX, startY = 200, 0
    return {
        length = 100,
        beamjoyLayout = {
            spawns = { { x = startX + routeForwardX * 3, y = startY + routeForwardY * 3, z = 250 } },
            finish = { x = startX + routeForwardX * 100, y = startY + routeForwardY * 100,
                z = 250 + segmentRise, width = 20, height = 6 },
        },
        subTrackPositions = { { x = startX / 4, y = startY, z = 250, hdg = 0 } },
        subPieces = { { { piece = "init" }, { piece = "freeForward", length = 100 } } },
    }
end
local function makeSegment()
    return { index = 2, points = {
        { position = { x = builderOrigin, y = 0, z = 250 }, width = segmentWidth },
        { position = { x = builderOrigin + routeForwardX * 100, y = routeForwardY * 100,
            z = 250 + segmentRise }, width = segmentWidth },
    } }
end
extensions = { util_trackBuilder_splineTrack = {
    load = function(track)
        builderOrigin = movesBuilder and track.subTrackPositions[1].x * 4 or 200
        return true
    end,
    removeTrack = function() builderOrigin = nil; return true end,
    getSegmentInfo = makeSegment,
    getEndOfTrack = makeSegment,
}, core_input_actionFilter = {
    setGroup = function(name, actions) filteredActions = actions end,
    addAction = function() end,
} }
extensions.hook = function(name, ...)
    if name == "onBJScenarioChanged" and restrictionsModule then
        restrictionsModule.onBJScenarioChanged()
    elseif name == "onBJRequestRestrictions" and mode then
        mode.onBJRequestRestrictions(select(1, ...))
    elseif name == "onBJRequestCanSpawnVehicle" and (propFault == "other_hook_denies"
        or (propFault == "deny_base_after_spawn" and spawnCallsThisBatch > 1)) then
        local request = select(1, ...)
        request.state = false
    end
end
spawnPrefab = function(name, _, position)
    assert(not activePrefab)
    prefabOffset = tonumber(position:match("^(-?%d+)"))
    activePrefab = name
    return true
end
removePrefab = function(name)
    removeAttempts = removeAttempts + 1
    assert(activePrefab == name)
    if failNextRemove or failRemoveCount > 0 then
        failNextRemove = false
        failRemoveCount = math.max(0, failRemoveCount - 1)
        return false
    end
    activePrefab = nil
    removed[#removed + 1] = name
    return true
end
scenetree = { findObject = function(name)
    assert(activePrefab)
    local second = name == "avalancheResetTrigger1"
    return { getPosition = function()
        return {
            x = 199.783981 + (movesTriggers and prefabOffset or 0),
            y = second and 194.65657 or -194.433517,
            z = second and 245.712494 or 255.235764,
        }
    end }
end }
MPConfig = { getNickname = function() return "local player" end }
LogError = function() end
log = function(level, category, message)
    clientLogs[#clientLogs + 1] = { level = level, category = category, message = message }
end

local runner = dofile(clientDir .. "avalancheRunner.lua")
package.loaded["ge/extensions/beamjoy/avalancheRunner"] = runner
local function findUpvalue(fn, target, seen)
    if type(fn) ~= "function" then return nil end
    seen = seen or {}
    if seen[fn] then return nil end
    seen[fn] = true
    for index = 1, 128 do
        local name, value = debug.getupvalue(fn, index)
        if name == nil then break end
        if name == target then return value end
        local nested = type(value) == "function" and findUpvalue(value, target, seen) or nil
        if nested ~= nil then return nested end
    end
end
local pendingDiagnostic = findUpvalue(runner.updateProps, "diagnostic")
assert(type(pendingDiagnostic) == "function", "runner diagnostic helper must remain reachable for its regression")
;(function()
    local reservePadPoints = findUpvalue(runner.updateProps, "reservePadPoints")
    assert(type(reservePadPoints) == "function")
    local originalBe = be
    local originalVec3 = vec3
    be = { getSurfaceHeightBelow = function(_, point) return point.z - 5 end }
    vec3 = function(x, y, z) return { x = x, y = y, z = z } end
    local route = { start = { x = 200, y = 0, z = 250 }, forward = { x = 0, y = 1 },
        width = 20, samples = { { progress = 0, z = 250, width = 20 },
            { progress = 100, z = 280, width = 20 } } }
    local pads = reservePadPoints(route, 0, 12)
    expect("twelve pads fit a measured route segment", pads and #pads == 12
        and math.abs(pads[1].x - 200) > 10)
    route.start.x = 2800
    pads = reservePadPoints(route, 2600, 4)
    expect("pads follow the second arena offset", pads and pads[1].x > 2600)
    route.samples[2].progress = 5
    local absent, reason = reservePadPoints(route, 2600, 12)
    expect("short segment rejects pad geometry", absent == nil and reason == "pad_candidate_unavailable")
    route.samples[2].progress = 100
    be.getSurfaceHeightBelow = function() error("surface unavailable") end
    absent, reason = reservePadPoints(route, 2600, 4)
    expect("surface probe failure rejects pad", absent == nil and reason == "pad_surface_query_failed")
    be.getSurfaceHeightBelow = function(_, point) return point.z - 5 + (point.x % 1) * 2 end
    absent, reason = reservePadPoints(route, 2600, 4)
    expect("uneven footprint rejects pad", absent == nil and reason == "pad_candidate_unavailable")
    be = originalBe
    vec3 = originalVec3
end)()
local originalWaitTestTime = nowMs
local resetWaitState = { active = false, sessionId = "wait-regression", round = 4, epoch = 8, poolGeneration = 3 }
runner.updateProps(resetWaitState)
local function pendingSample(round, epoch, poolGeneration, generation)
    return pendingDiagnostic("prop_sync_pending", {
        reason = "network_registration_pending", sessionId = "wait-regression", round = round,
        epoch = epoch, poolGeneration = poolGeneration, generation = generation, vid = 77, index = 2,
    })
end
nowMs = 1000
local firstWait = pendingSample(4, 8, 3, 1)
nowMs = 1100
local firstWaitElapsed = pendingSample(4, 8, 3, 1)
expect("pending diagnostic measures the current exact wait", firstWait.context.waitMs == 0
    and firstWaitElapsed.context.waitMs == 100)
runner.updateProps(resetWaitState)
nowMs = 9000
local secondWait = pendingSample(4, 8, 3, 1)
expect("cancelled wait clears before an independent same-slot wait", secondWait.context.waitMs == 0)
nowMs = 9100
pendingSample(4, 8, 3, 1)
nowMs = 9200
local nextSlotGeneration = pendingSample(4, 8, 3, 2)
expect("new slot generation starts a fresh pending duration", nextSlotGeneration.context.waitMs == 0)
runner.updateProps({ active = false, sessionId = "wait-regression", round = 4, epoch = 8, poolGeneration = 4 })
nowMs = 9300
local nextPoolGeneration = pendingSample(4, 8, 4, 2)
expect("reset and pool generation change clear old pending duration",
    nextPoolGeneration.context.waitMs == 0 and nextPoolGeneration.context.sessionId == "wait-regression"
        and nextPoolGeneration.context.round == 4 and nextPoolGeneration.context.epoch == 8
        and nextPoolGeneration.context.poolGeneration == 4)
nowMs = originalWaitTestTime
local releaseAckTargets = { beamjoy_avalancheRunner = runner }
local callbacks = {}
beamjoy_communications = {
    addHandler = function(name, fn) callbacks[name] = fn end,
    send = function(name, sessionId, round, ready, extra)
        if name == "avalancheStateRequest" then
            stateRequests = stateRequests + 1
        elseif name == "avalancheLeave" then
            leaveRequests = leaveRequests + 1
            leaveMessages[#leaveMessages + 1] = { sessionId = sessionId, generation = round }
        elseif name == "avalancheStartReady" then
            startReadyReports[#startReadyReports + 1] = { sessionId = sessionId, round = round }
        elseif name == "avalancheFinish" then
            finishReports[#finishReports + 1] = { sessionId = sessionId, round = round, elapsed = ready }
        elseif name == "avalancheReturnReady" then
            returnAcks[#returnAcks + 1] = { sessionId = sessionId, round = round }
        elseif name == "avalancheCleanupReady" then
            cleanupAcks[#cleanupAcks + 1] = { sessionId = sessionId, round = round, ticket = ready }
        elseif name == "avalanchePropsReady" then
            propReadyReports[#propReadyReports + 1] = {
                sessionId = sessionId, round = round, ready = ready, diagnostic = extra,
            }
        end
    end,
}
beamjoy_communications_ui = {
    send = function() end,
    addHandler = function(name, fn) uiHandlers[name] = fn end,
}
mode = dofile(clientDir .. "avalanche.lua")
releaseAckTargets.beamjoy_avalanche = mode
mode.onInit()
restrictionsModule = dofile(testsDir .. "/fixtures/beamjoy_v2_0_1/restrictions.lua")
restrictionsModule.onInit()
local function lobby(id, sequence, offset)
    return { active = true, sessionId = id, sequence = sequence, map = "west_coast_usa",
        phase = "LOBBY", trackId = "Bumps", offsetX = offset, round = 0, epoch = 1, participants = {},
        propProfiles = {
            Bumps = { releaseSpeed = 12, spawnProgress = { 0.78, 0.66, 0.54, 0.42 }, offsetAware = true },
            ["Straight Up"] = { releaseSpeed = 18, spawnProgress = { 0.78, 0.66, 0.54, 0.42 }, offsetAware = true },
        } }
end

local previewLobby = lobby("a", 1, 0)
previewLobby.participants = { { playerID = 7, playerName = "local player", status = "WAITING", membershipGeneration = 101 } }
callbacks.avalancheState(previewLobby)
expect("first client track uses authored geometry", builderOrigin == 200 and prefabOffset == 0)
for _ = 1, 6 do
    nowMs = nowMs + 5000
    mode.onUpdate()
end
expect("ordinary pre-round lobby wait does not poll for state", stateRequests == 0)
uiHandlers.BJAvalancheLeave("a")
expect("leaving a pre-round lobby sends the leave request", leaveRequests == 1)
nowMs = nowMs + 1000
mode.onUpdate()
expect("dropped lobby Leave is retransmitted with its membership generation", leaveRequests == 2
    and leaveMessages[2].generation == 101)
nowMs = nowMs + 4000
mode.onUpdate()
expect("pending lobby exit requests state after five seconds", stateRequests == 1)
local stillInPreview = lobby("a", 2, 0)
stillInPreview.participants = previewLobby.participants
callbacks.avalancheState(stillInPreview)
nowMs = nowMs + 4999
mode.onUpdate()
expect("fresh lobby snapshot preserves the pending exit rate limit", stateRequests == 1)
nowMs = nowMs + 1
mode.onUpdate()
expect("pending lobby exit retries after another five seconds", stateRequests == 2)
for _ = 1, 4 do
    nowMs = nowMs + 5000
    mode.onUpdate()
end
expect("lost pre-round INACTIVE triggers automatic state recovery", stateRequests > 0)
expect("preview track remains until the server confirms departure", activePrefab == "beamjoy-avalanche-a")
callbacks.avalancheState({ active = false, sequence = 3 })
expect("confirmed pre-round departure cleans the preview track", activePrefab == nil and builderOrigin == nil)
callbacks.avalancheState(lobby("b", 4, 2600))
expect("joining the second session translates track, prefab and finish",
    builderOrigin == 2800 and prefabOffset == 2600 and mode.state.runtimeRoute.finish.x == 2800)
expect("first client prefab was released by its own name", removed[1] == "beamjoy-avalanche-a")
local preRoundRecoveryRequests = stateRequests
for _ = 1, 6 do
    nowMs = nowMs + 5000
    mode.onUpdate()
end
expect("re-entered lobby does not inherit the prior leave watchdog",
    stateRequests == preRoundRecoveryRequests and activePrefab == "beamjoy-avalanche-b")
callbacks.avalancheState(lobby("a", 1, 0))
callbacks.avalancheState({ active = false, sequence = 2 })
expect("stale private snapshots cannot replace or clean up the second route",
    mode.state.sessionId == "b" and activePrefab == "beamjoy-avalanche-b")
local startedLobby = lobby("b", 5, 2600)
startedLobby.phase = "COUNTDOWN"
callbacks.avalancheState(startedLobby)
local requestsBeforeLobbyStart = stateRequests
nowMs = nowMs + 4999
mode.onUpdate()
expect("started lobby keeps the watchdog's five-second delay", stateRequests == requestsBeforeLobbyStart)
nowMs = nowMs + 1
mode.onUpdate()
expect("started lobby resumes normal state recovery", stateRequests == requestsBeforeLobbyStart + 1)

local function runningState(id, sequence, phase)
    local state = lobby(id, sequence, 0)
    state.phase, state.round = phase, 4
    return state
end
callbacks.avalancheState(runningState("host-left", 10, "ACTIVE"))
local phaseWatchdogRequests = stateRequests
nowMs = nowMs + 4999
mode.onUpdate()
expect("watchdog waits five seconds before requesting state", stateRequests == phaseWatchdogRequests)
nowMs = nowMs + 1
mode.onUpdate()
expect("lost host-leave INACTIVE triggers recovery request", stateRequests == phaseWatchdogRequests + 1)
nowMs = nowMs + 4999
mode.onUpdate()
expect("state watchdog rate-limits recovery requests", stateRequests == phaseWatchdogRequests + 1)
nowMs = nowMs + 1
mode.onUpdate()
expect("state watchdog retries at bounded interval", stateRequests == phaseWatchdogRequests + 2)
callbacks.avalancheState({ active = false, phase = "INACTIVE", sequence = 11 })
nowMs = nowMs + 20000
mode.onUpdate()
expect("fresh INACTIVE stops recovery polling", stateRequests == phaseWatchdogRequests + 2)
callbacks.avalancheState(runningState("results-timeout", 12, "RESULTS"))
nowMs = nowMs + 5000
mode.onUpdate()
expect("lost RESULTS timeout transition is recovered", stateRequests == phaseWatchdogRequests + 3)
callbacks.avalancheState({ active = false, phase = "INACTIVE", sequence = 13 })
callbacks.avalancheState(runningState("neighbor", 14, "ACTIVE"))
nowMs = nowMs + 5000
mode.onUpdate()
expect("watchdog recovery is scoped to current session", stateRequests == phaseWatchdogRequests + 4
    and mode.state.sessionId == "neighbor")
callbacks.avalancheState(runningState("neighbor", 13, "RESULTS"))
expect("stale phase transition is ignored", mode.state.phase == "ACTIVE")
callbacks.avalancheState({ active = false, phase = "INACTIVE", sequence = 15 })
nowMs = nowMs + 10000
mode.onUpdate()
expect("inactive session leaves watchdog stopped", stateRequests == phaseWatchdogRequests + 4)
returnAcks = {}
nowMs = 1000

movesTriggers = false
callbacks.avalancheState(lobby("c", 16, 2600))
expect("untranslated triggers fail closed before admitting the client",
    mode.state.runtimeErrorCode == "prefab_spawn_failed" and not activePrefab and not builderOrigin)
movesTriggers, movesBuilder = true, false
callbacks.avalancheState(lobby("c", 17, 2600))
expect("untranslated builder fails closed before spawning a prefab",
    mode.state.runtimeErrorCode == "unsupported_track_geometry" and not activePrefab and not builderOrigin)

mode.onServerLeave()
movesBuilder = true
callbacks.avalancheState(lobby("d", 1, 0))
expect("new server connection accepts a fresh snapshot sequence", activePrefab == "beamjoy-avalanche-d")
mode.onServerLeave()

local vehicleMoves = {}
local currentVehicleAvailable = true
local ignoreNextVehicleMove = false
local function vector(x, y, z)
    local value = { x = x, y = y, z = z }
    function value:length() return math.sqrt(self.x * self.x + self.y * self.y + self.z * self.z) end
    function value:normalized()
        local length = self:length()
        return vector(self.x / length, self.y / length, self.z / length)
    end
    return value
end
vec3 = function(x, y, z)
    vec3Calls = vec3Calls + 1
    if propFault == "transform_failed" and vec3Calls >= 5 then error("transform vector failed") end
    if type(x) == "table" then return vector(x.x, x.y, x.z) end
    return vector(x, y, z)
end
local playerVehicle = { jbeam = "pickup", froze = "0", getID = function() return 55 end,
    getPosition = function() return currentPosition end, getVelocity = function() return vector(0, 0, 0) end,
    queueLuaCommand = function(self, command)
        local target, vid, token, round, epoch = command:match(
            "([%w_]+)%.onParticipantHoldAck%((%d+), (%d+), (%d+), (%d+),")
        if target then mode.onParticipantHoldAck(tonumber(vid), tonumber(token), tonumber(round),
            tonumber(epoch), mode.state.sessionId) end
    end }
local otherVehicle = { jbeam = "pickup", getID = function() return 56 end }
local originalObject = playerVehicle
local selectedVehicle = playerVehicle
local savedPosition, savedDirection, savedUp = vector(12, 34, 56), vector(0, 1, 0), vector(0, 0, 1)
local currentPosition, currentDirection, currentUp = savedPosition, savedDirection, savedUp
playerVehicle.getPosition = function() return currentPosition end
beamjoy_vehicles = {
    WALKING = "unicycle",
    TYPES = { PROP = "prop" },
    getCurrentOwn = function()
        if selectedVehicle == otherVehicle or currentVehicleAvailable then
            return { vid = selectedVehicle:getID(), veh = selectedVehicle, type = "car" }
        end
    end,
    getVehicle = function(vid)
        if vid == 55 and currentVehicleAvailable then return { isLocal = true, veh = originalObject } end
        if vid == 56 then return { isLocal = true, veh = otherVehicle } end
    end,
    getVehiclePositionRotation = function() return currentPosition, currentDirection, currentUp end,
    setFreeze = function(vid, frozen)
        local vehicle = vid == 55 and originalObject or nil
        if vehicle then vehicle.froze = frozen and "1" or "0" end
    end,
    setVehiclePositionRotation = function(veh, position, direction, up, options)
        vehicleMoves[#vehicleMoves + 1] = { vehicle = veh, position = position,
            direction = direction, up = up, options = options }
        if ignoreNextVehicleMove then
            ignoreNextVehicleMove = false
            return
        end
        currentPosition, currentDirection, currentUp = position, direction, up
    end,
}
be = {
    getSurfaceHeightBelow = function(_, point) return point.z - 5 end,
    getPlayerVehicle = function() return playerVehicle end,
    getObjectByID = function(_, vid)
        if vid == 55 and currentVehicleAvailable then return originalObject end
        if vid == 56 then return otherVehicle end
    end,
}
callbacks.avalancheState(lobby("restore", 1, 0))
local countdownPose = lobby("restore", 2, 0)
countdownPose.phase, countdownPose.round, countdownPose.hostID = "COUNTDOWN", 1, 7
countdownPose.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
callbacks.avalancheState(countdownPose)
expect("real v2.0.1 restrictions filter blocks node grabber during COUNTDOWN",
    table.concat(filteredActions, ","):find("nodegrabberGrab", 1, true) ~= nil)
local active = lobby("restore", 3, 0)
active.phase, active.round, active.hostID, active.propOwnerID = "ACTIVE", 1, 7, false
active.startCount = 1
active.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
callbacks.avalancheState(active)
local placed, placeError = runner.placeForRound(active)
expect("round placement saves the player's original vehicle pose", placed and vehicleMoves[1]
    and vehicleMoves[1].position.x == 200 and placeError == nil)
local waitingAfterMissedReady = lobby("restore", 3.5, 0)
waitingAfterMissedReady.phase, waitingAfterMissedReady.round = "ACTIVE", 1
waitingAfterMissedReady.participants = { { playerID = 7, playerName = "local player", status = "WAITING", startSlot = 1 } }
currentVehicleAvailable = false
callbacks.avalancheState(waitingAfterMissedReady)
expect("excluded placed racer stays restricted while return waits for its vehicle",
    table.concat(filteredActions, ","):find("nodegrabberGrab", 1, true) ~= nil
        and runner.isTrackReady(waitingAfterMissedReady) and activePrefab == "beamjoy-avalanche-restore")
currentVehicleAvailable = true
mode.onUpdate()
expect("excluded racer returns before restrictions clear and shared track stays active",
    vehicleMoves[#vehicleMoves].position == savedPosition
        and not table.concat(filteredActions, ","):find("nodegrabberGrab", 1, true)
        and runner.isTrackReady(waitingAfterMissedReady) and activePrefab == "beamjoy-avalanche-restore")
active.sequence = 3.6
callbacks.avalancheState(active)
local restrictions = {}
mode.onBJRequestRestrictions({ addAll = function(_, actions)
    for _, action in ipairs(actions) do restrictions[action] = true end
end })
local spawnRequest = { state = true }
mode.onBJRequestCanSpawnVehicle(spawnRequest, "pickup", nil, "spawn")
local resetRequest = { state = true }
mode.onBJRequestCurrentVehicleReset(resetRequest, "repair")
expect("active racers cannot move props by hand or spawn another vehicle",
    restrictions.nodegrabberGrab and restrictions.nodegrabberPadMode and spawnRequest.state == false
        and resetRequest.state == false)
expect("real v2.0.1 restrictions filter blocks node grabber during ACTIVE",
    table.concat(filteredActions, ","):find("nodegrabberGrab", 1, true) ~= nil)
local result = lobby("restore", 4, 0)
result.phase, result.round, result.winner = "RESULTS", 1, { playerID = 7, playerName = "local player" }
result.participants = active.participants
callbacks.avalancheState(result)
local returned = vehicleMoves[#vehicleMoves]
expect("results return the same vehicle to its saved position and orientation",
    returned and returned.position == savedPosition and returned.direction == savedDirection
        and returned.up == savedUp and returned.options.cling == false
        and #returnAcks == 1 and returnAcks[1].round == 1)
currentPosition = vector(17, 34, 56)
currentDirection, currentUp = vector(0, 1, 0), vector(0, 0, 1)
local activeAgain = lobby("restore", 5, 0)
activeAgain.phase, activeAgain.round, activeAgain.hostID, activeAgain.propOwnerID = "ACTIVE", 2, 7, false
activeAgain.startCount = 1
activeAgain.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
callbacks.avalancheState(activeAgain)
local placedAgain = runner.placeForRound(activeAgain)
local resultsAgain = lobby("restore", 6, 0)
resultsAgain.phase, resultsAgain.round = "RESULTS", 2
resultsAgain.participants = activeAgain.participants
callbacks.avalancheState(resultsAgain)
expect("second round captures and restores a new round-specific pose",
    placedAgain and currentPosition.x == 17 and vehicleMoves[#vehicleMoves].position.x == 17
        and #returnAcks == 2 and returnAcks[2].round == 2)
local inactive = { active = false, sequence = 7 }
callbacks.avalancheState(inactive)
expect("real restrictions module removes node grabber filter after session exit",
    not table.concat(filteredActions, ","):find("nodegrabberGrab", 1, true))
callbacks.avalancheState(lobby("leave-test", 8, 0))
local leavingRound = lobby("leave-test", 9, 0)
leavingRound.phase, leavingRound.round, leavingRound.hostID = "ACTIVE", 1, 7
leavingRound.startCount = 1
leavingRound.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
callbacks.avalancheState(leavingRound)
local leavingSavedPosition = currentPosition
local leavingSavedDirection, leavingSavedUp = currentDirection, currentUp
local leavingPlaced = runner.placeForRound(leavingRound)
local movesBeforeLeave = #vehicleMoves
currentVehicleAvailable = false
callbacks.avalancheState({ active = false, sequence = 10 })
expect("failed exit return keeps the track loaded while the player vehicle is unavailable",
    leavingPlaced and #vehicleMoves == movesBeforeLeave and mode.state.active == false
        and activePrefab == "beamjoy-avalanche-leave-test" and builderOrigin ~= nil)
currentVehicleAvailable = true
mode.onUpdate()
local leaveReturn = vehicleMoves[#vehicleMoves]
expect("leaving an active lobby restores the saved pose before the track is removed",
    #vehicleMoves == movesBeforeLeave + 1 and leaveReturn
        and leaveReturn.position == leavingSavedPosition and leaveReturn.direction == leavingSavedDirection
        and leaveReturn.up == leavingSavedUp and not activePrefab and not builderOrigin)

local freeRequest = { state = true }
mode.state.phase = "LOBBY"
mode.onBJRequestCanSpawnVehicle(freeRequest, "pickup", nil, "spawn")
expect("spawn permission remains unchanged outside the race", freeRequest.state == true)
callbacks.avalancheState(lobby("cancel-test", 11, 0))
local cancelRound = lobby("cancel-test", 12, 0)
cancelRound.phase, cancelRound.round, cancelRound.hostID = "ACTIVE", 1, 7
cancelRound.startCount = 1
cancelRound.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
callbacks.avalancheState(cancelRound)
local cancelSavedPosition = currentPosition
local cancelSavedDirection, cancelSavedUp = currentDirection, currentUp
local cancelPlaced = runner.placeForRound(cancelRound)
local cancelledToLobby = lobby("cancel-test", 13, 0)
cancelledToLobby.round = 1
cancelledToLobby.cleanupSessionId, cancelledToLobby.cleanupRound, cancelledToLobby.cleanupTicket = "cancel-test", 1, 1
local cleanupsBeforeCancel = #cleanupAcks
failNextRemove = true
callbacks.avalancheState(cancelledToLobby)
expect("ACTIVE cancellation restores the car before attempting to clean the track",
    cancelPlaced and currentPosition == cancelSavedPosition and currentDirection == cancelSavedDirection
        and currentUp == cancelSavedUp and activePrefab == "beamjoy-avalanche-cancel-test"
        and #cleanupAcks == cleanupsBeforeCancel)
nowMs = nowMs + 251
mode.onUpdate()
expect("canceled round acknowledges cleanup once track and prefab are removed",
    not activePrefab and not builderOrigin and #cleanupAcks == cleanupsBeforeCancel + 1
        and cleanupAcks[#cleanupAcks].sessionId == "cancel-test" and cleanupAcks[#cleanupAcks].round == 1
        and cleanupAcks[#cleanupAcks].ticket == 1)
callbacks.avalancheState({ active = false, sequence = 14 })
expect("later lobby exit removes the track after the canceled round's car return",
    not activePrefab and not builderOrigin)

callbacks.avalancheState(lobby("late-results", 15, 0))
local lateRound = lobby("late-results", 16, 0)
lateRound.phase, lateRound.round, lateRound.hostID = "ACTIVE", 1, 7
lateRound.startCount = 1
lateRound.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
local lateReturnPosition = currentPosition
callbacks.avalancheState(lateRound)
local latePlaced = runner.placeForRound(lateRound)
currentVehicleAvailable = false
local lateResults = lobby("late-results", 17, 0)
lateResults.phase, lateResults.round, lateResults.participants = "RESULTS", 1, lateRound.participants
callbacks.avalancheState(lateResults)
local movesBeforeLateExit = #vehicleMoves
selectedVehicle = otherVehicle
callbacks.avalancheState({ active = false, sequence = 18 })
expect("single inactive snapshot retains route while RESULTS vehicle is unavailable",
    latePlaced and #vehicleMoves == movesBeforeLateExit and activePrefab == "beamjoy-avalanche-late-results")
callbacks.avalancheState(lobby("replacement-session", 19, 2600))
local replacementCountdown = lobby("replacement-session", 20, 2600)
replacementCountdown.phase, replacementCountdown.round = "COUNTDOWN", 1
callbacks.avalancheState(replacementCountdown)
currentVehicleAvailable = true
originalObject = { jbeam = "pickup" }
mode.onUpdate()
expect("a different object reusing the original ID cannot be returned",
    #vehicleMoves == movesBeforeLateExit and activePrefab == "beamjoy-avalanche-late-results")
originalObject = playerVehicle
mode.onUpdate()
expect("delayed return moves the original car despite selection of a second local car",
    #vehicleMoves == movesBeforeLateExit + 1 and vehicleMoves[#vehicleMoves].vehicle == playerVehicle
        and currentPosition == lateReturnPosition and activePrefab == "beamjoy-avalanche-replacement-session"
        and builderOrigin ~= nil)
selectedVehicle = playerVehicle
callbacks.avalancheState({ active = false, sequence = 21 })

callbacks.avalancheState(lobby("waiting-round", 22, 0))
local waitingRound1 = lobby("waiting-round", 23, 0)
waitingRound1.phase, waitingRound1.round, waitingRound1.hostID = "ACTIVE", 1, 7
waitingRound1.startCount = 1
waitingRound1.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
callbacks.avalancheState(waitingRound1)
runner.placeForRound(waitingRound1)
local waitingResults1 = lobby("waiting-round", 24, 0)
waitingResults1.phase, waitingResults1.round, waitingResults1.participants = "RESULTS", 1, waitingRound1.participants
callbacks.avalancheState(waitingResults1)
local waitingLobby = lobby("waiting-round", 25, 0)
waitingLobby.round = 1
callbacks.avalancheState(waitingLobby)
expect("normal RESULTS to LOBBY transition removes the completed arena geometry",
    not activePrefab and not builderOrigin)
local refreshedWaitingLobby = lobby("waiting-round", 26, 0)
refreshedWaitingLobby.round = 1
callbacks.avalancheState(refreshedWaitingLobby)
expect("reopening Avalanche in the completed lobby does not reload its route",
    not activePrefab and not builderOrigin and mode.state.cleanupTrack == true)
local waitingRound2 = lobby("waiting-round", 27, 0)
waitingRound2.phase, waitingRound2.round, waitingRound2.hostID = "COUNTDOWN", 2, 7
waitingRound2.startCount = 1
waitingRound2.participants = { { playerID = 7, playerName = "local player", status = "WAITING" } }
currentVehicleAvailable = false
callbacks.avalancheState(waitingRound2)
local waitingPlaced, waitingError = runner.placeForRound(waitingRound2)
local waitingAcksBeforeResults = #returnAcks
local waitingResults = lobby("waiting-round", 28, 0)
waitingResults.phase, waitingResults.round, waitingResults.participants = "RESULTS", 2, waitingRound2.participants
callbacks.avalancheState(waitingResults)
expect("unplaced WAITING player does not reuse prior round pose or block return ACK",
    not waitingPlaced and waitingError.code == "spawn_failed"
        and #returnAcks == waitingAcksBeforeResults + 1
        and returnAcks[#returnAcks].round == 2)
currentVehicleAvailable = true
callbacks.avalancheState({ active = false, sequence = 29 })

local trackForCleanup = lobby("retry-cleanup", 30, 0)
callbacks.avalancheState(trackForCleanup)
failNextRemove = true
callbacks.avalancheState({ active = false, sequence = 31 })
expect("transient prefab removal failure remains retryable", activePrefab == "beamjoy-avalanche-retry-cleanup")
nowMs = nowMs + 251
mode.onUpdate()
expect("inactive update retries prefab removal until cleanup succeeds", not activePrefab and not builderOrigin)

callbacks.avalancheState(lobby("bounded-return", 32, 0))
local boundedRound = lobby("bounded-return", 33, 0)
boundedRound.phase, boundedRound.round, boundedRound.hostID = "ACTIVE", 1, 7
boundedRound.startCount = 1
boundedRound.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
callbacks.avalancheState(boundedRound)
local boundedPlaced = runner.placeForRound(boundedRound)
currentVehicleAvailable = false
callbacks.avalancheState({ active = false, sequence = 34 })
local movesBeforeExpiredReturn = #vehicleMoves
nowMs = nowMs + 25001
mode.onUpdate()
expect("expired return applies its snapshot once and releases route restrictions",
    boundedPlaced and mode.state.active == false and not activePrefab and not builderOrigin)
currentVehicleAvailable = true
mode.onUpdate()
expect("expired return does not restart the bounded wait or move a later vehicle",
    #vehicleMoves == movesBeforeExpiredReturn)

callbacks.avalancheState(lobby("cleanup-old", 35, 0))
failRemoveCount = 2
local nextCountdown = lobby("cleanup-next", 36, 2600)
nextCountdown.phase, nextCountdown.round = "COUNTDOWN", 1
nextCountdown.hostID, nextCountdown.propOwnerID, nextCountdown.propPoolSize = 7, 7, 4
nextCountdown.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
local propReportsBeforeCleanupRetry = #propReadyReports
callbacks.avalancheState(nextCountdown)
expect("new countdown waits when prior prefab removal fails",
    mode.state.runtimeErrorCode == "cleanup_failed" and activePrefab == "beamjoy-avalanche-cleanup-old")
mode.onUpdate()
mode.onUpdate()
expect("repeated cleanup failures do not report a false prop readiness",
    #propReadyReports == propReportsBeforeCleanupRetry)
nowMs = nowMs + 251
mode.onUpdate()
expect("second cleanup failure remains pending during the longer backoff",
    mode.state.runtimeErrorCode == "cleanup_failed"
        and activePrefab == "beamjoy-avalanche-cleanup-old")
nowMs = nowMs + 501
mode.onUpdate()
expect("new countdown retries prior cleanup and then loads its own route",
    activePrefab == "beamjoy-avalanche-cleanup-next"
        and builderOrigin == 2800)

segmentRise = 30
local propObjects, propRegistry, propSpawnOptions, freezeCommands, releaseImpulses, pendingReleaseAcks = {}, {}, {}, {}, {}, {}
local runnerRegressions = { pendingParticipantHoldAcks = {}, pendingCycleResetAcks = {}, deferParticipantHoldAck = false }
local baseVehicle = { jbeam = "pickup", froze = "0", getID = function() return 55 end,
    getPosition = function() return currentPosition or vector(12, 34, 56) end,
    getVelocity = function() return vector(0, 0, 0) end,
    queueLuaCommand = function(self, command)
        local target, vid, token, round, epoch = command:match(
            "([%w_]+)%.onParticipantHoldAck%((%d+), (%d+), (%d+), (%d+),")
        if target then runnerRegressions.pendingParticipantHoldAcks[#runnerRegressions.pendingParticipantHoldAcks + 1] = {
            target = target, vid = tonumber(vid), token = tonumber(token), round = tonumber(round),
            epoch = tonumber(epoch), sessionId = mode.state.sessionId, object = self,
        } end
        if target and not runnerRegressions.deferParticipantHoldAck then
            local pendingAck = runnerRegressions.pendingParticipantHoldAcks[#runnerRegressions.pendingParticipantHoldAcks]
            pendingAck.result = releaseAckTargets[pendingAck.target].onParticipantHoldAck(
                pendingAck.vid, pendingAck.token, pendingAck.round, pendingAck.epoch, pendingAck.sessionId)
        end
    end }
beamjoy_vehicles = {
    WALKING = "unicycle",
    TYPES = { PROP = "prop" },
    vehicles = propRegistry,
    getCurrentOwn = function() return { vid = 55, veh = baseVehicle, type = "car" } end,
    getVehiclePositionRotation = function() return currentPosition, currentDirection, currentUp end,
    setVehiclePositionRotation = function(veh, position, direction, up)
        vehicleMoves[#vehicleMoves + 1] = { vehicle = veh, position = position }
        if ignoreNextVehicleMove then
            ignoreNextVehicleMove = false
            return
        end
        if veh.jbeam == "rocks" then veh.position = position
        else currentPosition, currentDirection, currentUp = position, direction, up end
    end,
    getVehicle = function(vid)
        if vid == 55 then return { isLocal = true, veh = baseVehicle } end
        if propFault == "registry_lookup_failed" then error("registry read failed") end
        if propFault == "registration_not_local" then
            local invalid = propRegistry[vid]
            if invalid then return { isLocal = false, type = "prop", veh = invalid.veh } end
        end
        if propFault == "registration_wrong_type" then
            local invalid = propRegistry[vid]
            if invalid then return { isLocal = true, type = "car", veh = invalid.veh } end
        end
        if propFault == "registration_locality_invalid" then
            local invalid = propRegistry[vid]
            if invalid then return { type = "prop", veh = invalid.veh, serverVID = vid, remoteVID = vid } end
        end
        if propFault == "registration_type_invalid" then
            local invalid = propRegistry[vid]
            if invalid then return { isLocal = true, veh = invalid.veh, serverVID = vid, remoteVID = vid } end
        end
        if propFault == "registration_object_mismatch" then
            local invalid = propRegistry[vid]
            if invalid then return { isLocal = true, type = "prop", veh = {}, serverVID = vid, remoteVID = vid } end
        end
        if propFault == "registration_pending" and propRegistry[vid] then
            local pending = {}
            for key, value in pairs(propRegistry[vid]) do pending[key] = value end
            pending.serverVID, pending.remoteVID = nil, nil
            return pending
        end
        return propRegistry[vid]
    end,
    setFreeze = function(vid, frozen)
        if propFault == "freeze_request_failed" then error("freeze request rejected") end
        if propFault == "freeze_not_applied" then return end
        if vid == 55 then
            baseVehicle.froze = frozen and "1" or "0"
            baseVehicle:queueLuaCommand(string.format("controller.setFreeze(%d)", frozen and 1 or 0))
            return
        end
        local object = propObjects[vid]
        local command = frozen and "controller.setFreeze(1)" or "controller.setFreeze(0)"
        freezeCommands[#freezeCommands + 1] = { vid = vid, command = command }
        object.froze = frozen and "1" or "0"
        if frozen then object.velocity = vector(0, 0, 0) end
        object:queueLuaCommand(command)
    end,
    onBJRequestCanSpawnVehicle = function(req) req.state = false end,
}
be = {
    getSurfaceHeightBelow = function(_, point)
        if propFault == "surface_query_failed" then error("surface query rejected") end
        if propFault == "surface_height_invalid" then return "unknown" end
        if propFault == "surface_height_mismatch" then return point.z - 2 end
        if propFault == "surface_delayed_success" then
            if nowMs < surfaceReadyAtMs then return point.z - 350 end
            return point.z - 5
        end
        return point.z - 5
    end,
    getPlayerVehicle = function()
        playerVehicleReads = playerVehicleReads + 1
        if propFault == "player_vehicle_query_failed" then error("vehicle lookup rejected") end
        if propFault == "player_vehicle_missing" then return nil end
        if propFault == "player_vehicle_is_prop" then return { jbeam = "rocks" } end
        if propFault == "player_vehicle_changed" and playerVehicleReads > 1 then
            return { jbeam = "pickup", getID = function() return 56 end }
        end
        return baseVehicle
    end,
    getObjectByID = function(_, vid)
        if propFault == "object_lookup_failed" and propObjects[vid] then error("object lookup failed") end
        if propFault == "object_replaced" and propObjects[vid] then return { jbeam = "rocks" } end
        if propFault == "model_changed" and propObjects[vid] then
            propObjects[vid].jbeam = "different_model"
            return propObjects[vid]
        end
        if propFault == "object_missing" and propObjects[vid] then return nil end
        return propObjects[vid] or (vid == 55 and baseVehicle or nil)
    end,
    enterVehicle = function() return true end,
}
quatFromDir = function(direction, up) return { direction = direction, up = up } end
local denyPropSpawn, holdPropDeletion, fallbackSpawnCalls = false, false, 0
extensions.vehicleSelector = { baseFunctions = { core_vehicles = { spawnNewVehicle = function(model, options)
    fallbackSpawnCalls = fallbackSpawnCalls + 1
    if propFault == "deny_base_after_spawn" then
        return core_vehicles.spawnNewVehicle(model, options)
    end
    if propFault == "selector_fallback_after_hook" then
        propFault = "selector_fallback_retry"
        return core_vehicles.spawnNewVehicle(model, options)
    end
    if propFault == "selector_global_cap" then return nil end
    return nil
end } } }
core_vehicles = { spawnNewVehicle = function(model, options)
    spawnCallsThisBatch = spawnCallsThisBatch + 1
    if propFault == "spawn_exception" then error("native spawn raised") end
    local request = { state = false }
    beamjoy_vehicles.onBJRequestCanSpawnVehicle(request, model, options.config, "spawn")
    mode.onBJRequestCanSpawnVehicle(request, model, options.config, "spawn")
    assert(request.state == true, "Avalanche system prop spawn was denied")
    extensions.hook("onBJRequestCanSpawnVehicle", request, model, options.config, "spawn")
    if propFault == "other_hook_denies" then return nil end
    if propFault == "deny_base_after_spawn" and spawnCallsThisBatch == 1 then return nil end
    if propFault == "selector_fallback_after_hook" or propFault == "selector_global_cap" then return nil end
    if propFault == "spawn_rejected_after_one" and spawnCallsThisBatch > 1 then return nil end
    if propFault == "spawn_rejected" then return nil end
    if denyPropSpawn then return nil end
    local vid = 100 + #propSpawnOptions + 1
    local object
    object = {
        jbeam = model,
        froze = "0",
        getID = function()
            if propFault == "vid_unavailable" then error("VID lookup failed") end
            if propFault == "vid_invalid" then return "bad-vid" end
            return vid
        end,
        getPosition = function()
            if propFault == "position_query_failed" then error("position lookup failed") end
            if propFault == "position_unavailable" then return nil end
            if propFault == "position_invalid" then return vector(0 / 0, 0, 0) end
            if propFault == "outside_track_bounds" then return vector(100000, 100000, 100000) end
            return object.position
        end,
        getVelocity = function()
            if propFault == "velocity_unavailable" then error("velocity unavailable") end
            if propFault == "velocity_nonzero" then return { x = 1, y = 0, z = 0 } end
            if propFault == "velocity_invalid" then return { x = 0 / 0, y = 0, z = 0 } end
            return object.velocity
        end,
        getRefNodeId = function() return 42 end,
        applyClusterVelocityScaleAdd = function(_, refNodeId, scale, vx, vy, vz)
            if scale == 0 then object.velocity = vector(0, 0, 0); return true end
            if not object.veThawed then error("impulse applied before VE thaw confirmation") end
            releaseImpulses[#releaseImpulses + 1] = {
                object = object, refNodeId = refNodeId, scale = scale, vx = vx, vy = vy, vz = vz,
            }
            object.velocity = vector(vx, vy, vz)
            if propFault == "impulse_false_after_effect" and #releaseImpulses == 2 then return false end
            if propFault == "impulse_exception_after_effect" and #releaseImpulses == 2 then
                error("velocity addition rejected after side effect")
            end
        end,
        queueLuaCommand = function(_, command)
            if propFault == "release_command_failed" and command:find("0", 1, true) then
                propQueueReleaseCalls = propQueueReleaseCalls + 1
                if propQueueReleaseCalls >= 2 then error("Lua release command rejected") end
            end
            if (propFault == "initial_freeze_command_failed" and command:find("1", 1, true))
                then
                error("Lua command rejected")
            end
            if propFault == "freeze_not_applied" then return end
            object.lastCommand = command
            if command:find("recovery.loadHome()", 1, true) then
                object.position = options.pos
                object.velocity = vector(0, 0, 0)
            end
            local releaseTarget, releaseVID, releaseToken, releaseRound, releaseEpoch, releaseCycle =
                command:match("([%w_]+)%.onPropReleaseAck%((%d+), (%d+), (%d+), (%d+), (%d+)%)")
            if releaseVID then
                pendingReleaseAcks[#pendingReleaseAcks + 1] = {
                    object = object, target = releaseTarget, vid = tonumber(releaseVID), token = tonumber(releaseToken),
                    round = tonumber(releaseRound), epoch = tonumber(releaseEpoch), cycle = tonumber(releaseCycle),
                    queuedAt = nowMs,
                }
            end
            local resetTarget, resetVID, resetToken, resetRound, resetEpoch, resetCycle =
                command:match("([%w_]+)%.onPropCycleResetAck%((%d+), (%d+), (%d+), (%d+), (%d+)%)")
            if resetVID then runnerRegressions.pendingCycleResetAcks[#runnerRegressions.pendingCycleResetAcks + 1] = {
                object = object, target = resetTarget, vid = tonumber(resetVID), token = tonumber(resetToken),
                round = tonumber(resetRound), epoch = tonumber(resetEpoch), cycle = tonumber(resetCycle),
            } end
        end,
        delete = function()
            propDeleteCalls = propDeleteCalls + 1
            if propDeleteFailures > 0 then
                propDeleteFailures = propDeleteFailures - 1
                error("temporary prop deletion failure")
            end
            if not holdPropDeletion then propObjects[vid], propRegistry[vid] = nil, nil end
        end,
    }
    object.position, object.velocity = options.pos, vector(0, 0, 0)
    propObjects[vid] = object
    propRegistry[vid] = { isLocal = true, type = "prop", veh = object, ownerID = 7,
        serverVID = "7-" .. tostring(vid), remoteVID = vid }
    propSpawnOptions[#propSpawnOptions + 1] = options
    return object
end }
local countdown = lobby("props", 37, 0)
countdown.phase, countdown.round, countdown.hostID, countdown.propOwnerID = "COUNTDOWN", 1, 7, 7
countdown.propPoolSize = 4
countdown.startCount = 1
countdown.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
propFault = nil
local readyReportsBeforeUnverifiableHold = #propReadyReports
callbacks.avalancheState(countdown)
expect("physical pool is created before countdown readiness", #propSpawnOptions == 4
    and #freezeCommands == 0 and #propReadyReports == readyReportsBeforeUnverifiableHold + 1
    and propReadyReports[#propReadyReports].ready == "pending")
expect("system prop authorization does not cover a user config or model", (function()
    local wrongConfig, wrongModel = { state = true }, { state = true }
    mode.onBJRequestCanSpawnVehicle(wrongConfig, "rocks", "user-config")
    mode.onBJRequestCanSpawnVehicle(wrongModel, "unknown_model", "rock2")
    return wrongConfig.state == false and wrongModel.state == false
end)())
;(function()
    local initialVIDs = {}
    for vid, object in pairs(propObjects) do
        initialVIDs[#initialVIDs + 1] = vid
        expect("reserved prop is beside the route", math.abs(object.position.x - 200) > segmentWidth / 2)
    end
    table.sort(initialVIDs)
    local pending, pendingStatus = runner.updateProps(countdown)
    expect("pad control interval blocks early ACK", pending == false and pendingStatus.code == "prop_sync_pending")
    nowMs = nowMs + 500
    expect("stable registered pool is ready", runner.updateProps(countdown) == true)
    local activePad = lobby("props", 38, 0)
    activePad.phase, activePad.round, activePad.hostID, activePad.propOwnerID = "ACTIVE", 1, 7, 7
    activePad.propPoolSize, activePad.releaseInterval, activePad.participants = 4, 1, countdown.participants
    runner.updateProps(activePad)
    local first = pendingReleaseAcks[1]
    expect("release moves exact registered object before impulse", first and first.vid == initialVIDs[1]
        and #releaseImpulses == 0 and #propSpawnOptions == 4)
    first.object.veThawed = true
    expect("stale release ACK is refused", not runner.onPropReleaseAck(first.vid, first.token,
        first.round, first.epoch, first.cycle + 1))
    -- A rejected callback cancels the ambiguous attempt; reset this fixture's round.
    mode.onServerLeave()
end)()
propObjects, propRegistry, propSpawnOptions, pendingReleaseAcks = {}, {}, {}, {}
beamjoy_vehicles.vehicles = propRegistry
;(function()
    diagnosticSequence = diagnosticSequence + 1
    local preparing = lobby("pad-cycle", diagnosticSequence, 0)
    preparing.phase, preparing.round, preparing.hostID, preparing.propOwnerID = "PREPARING", 1, 7, 7
    preparing.propPoolSize, preparing.participants = 4, countdown.participants
    callbacks.avalancheState(preparing)
    nowMs = nowMs + 500
    expect("new pool confirms after its own control interval", runner.updateProps(mode.state) == true)
    preparing.phase, preparing.releaseInterval = "ACTIVE", 1
    runner.updateProps(preparing)
    local first = pendingReleaseAcks[1]
    first.object.veThawed = true
    expect("exact release applies one impulse", runner.onPropReleaseAck(first.vid, first.token,
        first.round, first.epoch, first.cycle) and #releaseImpulses == 1)
    first.object.position = vector(1000, 1000, 500)
    expect("duplicate release cannot repeat impulse", runner.onPropReleaseAck(first.vid, first.token,
        first.round, first.epoch, first.cycle) and #releaseImpulses == 1)
    expect("released object retains owner and VID", propObjects[first.vid] == first.object
        and propRegistry[first.vid].ownerID == 7 and #propSpawnOptions == 4)
    expect("one prop enters reset", runner.requestPropCycleReset(preparing, first.vid))
    runner.updateProps(preparing)
    local reset = runnerRegressions.pendingCycleResetAcks[#runnerRegressions.pendingCycleResetAcks]
    expect("reset moves that object to its pad", reset and reset.object == first.object
        and #propSpawnOptions == 4 and #releaseImpulses == 1)
    expect("stale reset ACK cannot authorize cycle", not runner.onPropCycleResetAck(reset.vid,
        reset.token, reset.round, reset.epoch, reset.cycle - 1))
    expect("exact reset ACK is accepted", runner.onPropCycleResetAck(reset.vid,
        reset.token, reset.round, reset.epoch, reset.cycle))
    runner.updateProps(preparing)
    nowMs = nowMs + 500
    runner.updateProps(preparing)
    nowMs = nowMs + 1500
    runner.updateProps(preparing)
    nowMs = nowMs + 500
    runner.updateProps(preparing)
    local nextAck
    for _, candidate in ipairs(pendingReleaseAcks) do
        if candidate.vid == first.vid and candidate.cycle == first.cycle + 1 then nextAck = candidate end
    end
    expect("next cycle reuses the same VID without spawn", nextAck and #propSpawnOptions == 4)
    nextAck.object.veThawed = true
    expect("next cycle receives one new impulse", runner.onPropReleaseAck(nextAck.vid,
        nextAck.token, nextAck.round, nextAck.epoch, nextAck.cycle) and #releaseImpulses == 2)
    expect("old cycle callback cannot repeat impulse", not runner.onPropReleaseAck(first.vid,
        first.token, first.round, first.epoch, first.cycle) and #releaseImpulses == 2)
    propRegistry[first.vid].isLocal = false
    local owned, identityError = runner.updateProps(preparing)
    expect("lost local identity cancels the pool", owned == false and identityError
        and identityError.code == "prop_registry_not_local" and #releaseImpulses == 2)
    propRegistry[first.vid].isLocal = true
    mode.onServerLeave()
end)()
propFault = nil
-- Exercise the current pad -> in-place route -> pad lifecycle through public callbacks.
;(function()
    local function freshPool(name)
        mode.onServerLeave()
        propDeleteCalls = 0
        propObjects, propRegistry, propSpawnOptions = {}, {}, {}
        pendingReleaseAcks, releaseImpulses = {}, {}
        beamjoy_vehicles.vehicles = propRegistry
        propFault = nil
        diagnosticSequence = diagnosticSequence + 1
        local preparing = lobby(name, diagnosticSequence, 0)
        preparing.phase, preparing.round, preparing.hostID, preparing.propOwnerID = "PREPARING", 1, 7, 7
        preparing.propPoolSize = 4
        preparing.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
        callbacks.avalancheState(preparing)
        nowMs = nowMs + 500
        assert(runner.updateProps(mode.state) == true, "fixture requires a stable registered pad pool")
        local active = lobby(name, diagnosticSequence + 1, 0)
        active.phase, active.round, active.hostID, active.propOwnerID = "ACTIVE", 1, 7, 7
        active.propPoolSize, active.releaseInterval, active.participants = 4, 1, preparing.participants
        return preparing, active
    end
    local function releaseAck(index)
        local ack = pendingReleaseAcks[index]
        assert(ack, "scheduled release must queue an ACK")
        ack.object.veThawed = true
        return ack, runner.onPropReleaseAck(ack.vid, ack.token, ack.round, ack.epoch, ack.cycle)
    end
    local preparing, active = freshPool("matrix-schedule")
    local replica = { poolPlan = {} }
    for vid, registry in pairs(propRegistry) do
        replica.poolPlan[#replica.poolPlan + 1] = { ownerID = 7, networkVID = vid, status = "HELD" }
    end
    expect("all four exact remote replicas are ready", #replica.poolPlan == 4
        and runner.poolReplicasReady(replica))
    local firstRegistry = propRegistry[replica.poolPlan[1].networkVID]
    local originalServerVID = firstRegistry.serverVID
    firstRegistry.serverVID = firstRegistry.remoteVID
    expect("numeric remote identity cannot confirm a replica", not runner.poolReplicasReady(replica))
    firstRegistry.serverVID = originalServerVID
    runner.updateProps(active)
    expect("scheduler queues only first slot at ACTIVE boundary", #pendingReleaseAcks == 1
        and #releaseImpulses == 0 and #propSpawnOptions == 4)
    local first = pendingReleaseAcks[1]
    expect("stale token does not release first slot", not runner.onPropReleaseAck(first.vid,
        first.token + 100, first.round, first.epoch, first.cycle))
    local _, accepted = releaseAck(1)
    expect("first slot has one impulse after exact ACK", accepted and #releaseImpulses == 1)
    first.object.position = vector(1000, 1000, 500)
    expect("duplicate ACK after movement is idempotent", runner.onPropReleaseAck(first.vid,
        first.token, first.round, first.epoch, first.cycle) and #releaseImpulses == 1)
    for index = 2, 4 do
        for _ = 1, 8 do
            if #pendingReleaseAcks >= index then break end
            nowMs = nowMs + 500
            runner.updateProps(active)
        end
        local ack, ok = releaseAck(index)
        expect("slot " .. index .. " uses its own VID and one impulse", ok and ack.vid ~= first.vid
            and #pendingReleaseAcks == index and #releaseImpulses == index and #propSpawnOptions == 4)
    end
    local resetCount = #runnerRegressions.pendingCycleResetAcks
    nowMs = nowMs + 500
    runner.updateProps(active)
    nowMs = nowMs + 500
    runner.updateProps(active)
    expect("OOB requests reset of only its own VID", #runnerRegressions.pendingCycleResetAcks == resetCount)
    runner.updateProps(active)
    local reset = runnerRegressions.pendingCycleResetAcks[#runnerRegressions.pendingCycleResetAcks]
    expect("OOB reset moves the first object in place", reset and reset.vid == first.vid
        and reset.object == first.object and #propSpawnOptions == 4)
    expect("stale reset cycle cannot confirm", not runner.onPropCycleResetAck(reset.vid,
        reset.token, reset.round, reset.epoch, reset.cycle - 1))
    expect("exact OOB reset ACK confirms", runner.onPropCycleResetAck(reset.vid,
        reset.token, reset.round, reset.epoch, reset.cycle))
    runner.updateProps(active)
    nowMs = nowMs + 500
    runner.updateProps(active)
    nowMs = nowMs + 1500
    runner.updateProps(active)
    nowMs = nowMs + 500
    runner.updateProps(active)
    local cycleAck = pendingReleaseAcks[#pendingReleaseAcks]
    expect("cooldown reuses the first VID without spawn or delete", cycleAck.vid == first.vid
        and cycleAck.cycle == 2 and propObjects[first.vid] == first.object
        and propRegistry[first.vid].ownerID == 7 and #propSpawnOptions == 4
        and propDeleteCalls == 0)
    cycleAck.object.veThawed = true
    expect("second cycle adds exactly one impulse", runner.onPropReleaseAck(cycleAck.vid,
        cycleAck.token, cycleAck.round, cycleAck.epoch, cycleAck.cycle) and #releaseImpulses == 5)
    expect("old cycle cannot add an impulse", not runner.onPropReleaseAck(first.vid,
        first.token, first.round, first.epoch, first.cycle) and #releaseImpulses == 5)
    first.object.velocity = vector(0.2, 0, 0)
    local resetsBeforeStall = #runnerRegressions.pendingCycleResetAcks
    for _ = 1, 20 do
        nowMs = nowMs + 500
        runner.updateProps(active)
    end
    runner.updateProps(active)
    local stalled = runnerRegressions.pendingCycleResetAcks[#runnerRegressions.pendingCycleResetAcks]
    expect("stalled prop resets only its own VID after eight seconds", stalled
        and #runnerRegressions.pendingCycleResetAcks == resetsBeforeStall + 1
        and stalled.vid == first.vid and stalled.object == first.object
        and #propSpawnOptions == 4 and #releaseImpulses == 5)
    mode.onServerLeave()

    preparing, active = freshPool("matrix-remote")
    propRegistry[101].isLocal = false
    local ok, result = runner.updateProps(active)
    expect("remote owner identity rejects release", ok == false and result.code == "prop_registry_not_local"
        and #releaseImpulses == 0)
    propRegistry[101].isLocal = true
    mode.onServerLeave()

    preparing, active = freshPool("matrix-registration")
    propRegistry[101].serverVID = nil
    ok, result = runner.updateProps(active)
    expect("lost registration cancels before impulse", ok == false and result.code == "prop_registration_lost"
        and #releaseImpulses == 0)
    propRegistry[101].serverVID = "7-101"
    mode.onServerLeave()

    preparing, active = freshPool("matrix-ambiguous")
    runner.updateProps(active)
    releaseAck(1)
    nowMs = nowMs + 1000
    runner.updateProps(active)
    propFault = "impulse_false_after_effect"
    local second, secondOK = releaseAck(2)
    expect("ambiguous second impulse cancels without retry", secondOK == false
        and #releaseImpulses == 2 and #propSpawnOptions == 4)
    runner.updateProps(active)
    expect("cancelled ambiguous impulse stays single attempt", #releaseImpulses == 2)
    propFault = nil
    mode.onServerLeave()

    for _, deadline in ipairs({ 2999, 3000 }) do
        preparing, active = freshPool("matrix-deadline-" .. deadline)
        runner.updateProps(active)
        nowMs = nowMs + deadline
        local ack = pendingReleaseAcks[1]
        ack.object.veThawed = true
        local acceptedAtDeadline = runner.onPropReleaseAck(ack.vid, ack.token,
            ack.round, ack.epoch, ack.cycle)
        expect("ACK deadline " .. deadline .. " ms has exact boundary", acceptedAtDeadline == (deadline == 2999)
            and #releaseImpulses == (deadline == 2999 and 1 or 0))
        mode.onServerLeave()
    end
end)()

-- Exercise the complete RESULTS -> single INACTIVE -> replacement LOBBY path.
-- Cleanup retries are owned by one backoff even when network snapshots arrive.
mode.onServerLeave()
denyPropSpawn = false
local resultsSession = lobby("results-cleanup", 1, 0)
callbacks.avalancheState(resultsSession)
local resultsRound = lobby("results-cleanup", 2, 0)
resultsRound.phase, resultsRound.round, resultsRound.hostID = "ACTIVE", 1, 7
resultsRound.startCount = 1
resultsRound.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
currentPosition, currentDirection, currentUp = vector(-100, -100, 50), vector(1, 0, 0), vector(0, 0, 1)
local resultsSavedPosition, resultsSavedDirection, resultsSavedUp = currentPosition, currentDirection, currentUp
callbacks.avalancheState(resultsRound)
runnerRegressions.resultsPlacementOK = runner.placeForRound(resultsRound)
expect("results cleanup scenario captures this round's vehicle pose", runnerRegressions.resultsPlacementOK)
local results = lobby("results-cleanup", 3, 0)
results.phase, results.round, results.participants = "RESULTS", 1, resultsRound.participants
local acksBeforeUnconfirmedReturn = #returnAcks
ignoreNextVehicleMove = true
callbacks.avalancheState(results)
expect("RESULTS does not ACK until the vehicle reaches the saved pose",
    #returnAcks == acksBeforeUnconfirmedReturn)
local movesAfterFirstCommand = #vehicleMoves
mode.onUpdate()
expect("pending return does not send another move every frame",
    #vehicleMoves == movesAfterFirstCommand and #returnAcks == acksBeforeUnconfirmedReturn)
nowMs = nowMs + 501
mode.onUpdate()
expect("an ignored nil-returning move is repeated and ACK follows confirmed pose",
    #vehicleMoves == movesAfterFirstCommand + 1 and currentPosition == resultsSavedPosition
        and currentDirection == resultsSavedDirection and currentUp == resultsSavedUp
        and #returnAcks == acksBeforeUnconfirmedReturn + 1 and returnAcks[#returnAcks].round == 1)
failRemoveCount = 1
callbacks.avalancheState({ active = false, sequence = 4 })
expect("one INACTIVE snapshot retains arena geometry after transient cleanup failure",
    mode.state.runtimeErrorCode == "cleanup_failed" and activePrefab == "beamjoy-avalanche-results-cleanup")
local attemptsAfterFailure = removeAttempts
local replacementLobby = lobby("replacement-lobby", 5, 2600)
callbacks.avalancheState(replacementLobby)
for sequence = 6, 10 do
    replacementLobby.sequence = sequence
    callbacks.avalancheState(replacementLobby)
end
mode.onUpdate()
expect("replacement and duplicate snapshots respect cleanup backoff",
    removeAttempts == attemptsAfterFailure and activePrefab == "beamjoy-avalanche-results-cleanup"
        and mode.state.runtimeErrorCode == "cleanup_failed")
nowMs = nowMs + 251
mode.onUpdate()
expect("retry cleans the old arena and applies the newest lobby snapshot",
    removeAttempts == attemptsAfterFailure + 1
        and activePrefab == "beamjoy-avalanche-replacement-lobby" and builderOrigin == 2800)
-- The next round can reach RESULTS while older prefab cleanup is still retrying.
failRemoveCount = 2
callbacks.avalancheState({ active = false, sequence = 11 })
local blockedCountdown = lobby("unplaced-next", 12, 0)
blockedCountdown.phase, blockedCountdown.round, blockedCountdown.startCount = "COUNTDOWN", 1, 1
blockedCountdown.participants = resultsRound.participants
callbacks.avalancheState(blockedCountdown)
mode.onUpdate()
local blockedActive = lobby("unplaced-next", 13, 0)
blockedActive.phase, blockedActive.round = "ACTIVE", 1
blockedActive.participants = { { playerID = 7, playerName = "local player", status = "WAITING" } }
callbacks.avalancheState(blockedActive)
local blockedResults = lobby("unplaced-next", 14, 0)
blockedResults.phase, blockedResults.round, blockedResults.participants = "RESULTS", 1, blockedActive.participants
local acksBeforeBlockedResults, movesBeforeBlockedResults = #returnAcks, #vehicleMoves
callbacks.avalancheState(blockedResults)
mode.onUpdate()
expect("unplaced RESULTS ACK survives errors in cleanup of the previous session",
    #vehicleMoves == movesBeforeBlockedResults and #returnAcks == acksBeforeBlockedResults + 1
        and returnAcks[#returnAcks].sessionId == "unplaced-next"
        and mode.state.runtimeErrorCode == "cleanup_failed")
nowMs = nowMs + 251
mode.onUpdate()
nowMs = nowMs + 501
mode.onUpdate()
expect("previous prefab is still retried and removed while the new session is in RESULTS",
    not activePrefab and not builderOrigin and mode.state.runtimeErrorCode == nil)

callbacks.avalancheState(lobby("before-cancel", 15, 2600))
failRemoveCount = 2
callbacks.avalancheState({ active = false, sequence = 16 })
local beforeCancel = lobby("unplaced-cancel", 17, 0)
beforeCancel.phase, beforeCancel.round, beforeCancel.startCount = "COUNTDOWN", 1, 1
beforeCancel.participants = resultsRound.participants
callbacks.avalancheState(beforeCancel)
mode.onUpdate()
expect("old prefab blocks start placement while COUNTDOWN restrictions apply",
    #vehicleMoves == movesBeforeBlockedResults and activePrefab == "beamjoy-avalanche-before-cancel"
        and table.concat(filteredActions, ","):find("nodegrabberGrab", 1, true))
local cancelUnplaced = lobby("unplaced-cancel", 18, 0)
cancelUnplaced.round = 1
cancelUnplaced.cleanupSessionId, cancelUnplaced.cleanupRound, cancelUnplaced.cleanupTicket = "unplaced-cancel", 1, 3
local acksBeforeCancel = #cleanupAcks
callbacks.avalancheState(cancelUnplaced)
local spawnAfterCancellation = { state = true }
mode.onBJRequestCanSpawnVehicle(spawnAfterCancellation, "pickup")
expect("canceling before placement immediately clears race restrictions and keeps cleanup pending",
    mode.state.phase == "LOBBY" and spawnAfterCancellation.state
        and not table.concat(filteredActions, ","):find("nodegrabberGrab", 1, true)
        and mode.state.runtimeErrorCode == "cleanup_failed" and #cleanupAcks == acksBeforeCancel)
nowMs = nowMs + 251
mode.onUpdate()
nowMs = nowMs + 501
mode.onUpdate()
expect("unplaced cancellation completes cleanup without the return timeout",
    #vehicleMoves == movesBeforeBlockedResults and #cleanupAcks == acksBeforeCancel + 1
        and cleanupAcks[#cleanupAcks].sessionId == "unplaced-cancel" and not activePrefab and not builderOrigin)

local exitRound = lobby("exit-move-retry", 19, 0)
exitRound.phase, exitRound.round, exitRound.startCount = "ACTIVE", 1, 1
exitRound.participants = resultsRound.participants
local exitPose = currentPosition
callbacks.avalancheState(exitRound)
expect("exit retry scenario places the vehicle", runner.placeForRound(exitRound))
local exitResults = lobby("exit-move-retry", 20, 0)
exitResults.phase, exitResults.round, exitResults.participants = "RESULTS", 1, exitRound.participants
local exitAcks, exitMoves = #returnAcks, #vehicleMoves
local cleanupBeforeExit = #cleanupAcks
ignoreNextVehicleMove = true
callbacks.avalancheState(exitResults)
callbacks.avalancheState({
    active = false, phase = "INACTIVE", sequence = 21,
    cleanupSessionId = "exit-move-retry", cleanupRound = 1, cleanupTicket = 4,
})
expect("single INACTIVE keeps geometry after an ignored return command",
    #returnAcks == exitAcks and #vehicleMoves == exitMoves + 1 and activePrefab and builderOrigin)
nowMs = nowMs + 25001
ignoreNextVehicleMove = true
mode.onUpdate()
expect("timeout keeps a live car's geometry and sends no cleanup ACK",
    runner.hasPendingReturn() and activePrefab and builderOrigin and #cleanupAcks == cleanupBeforeExit)
nowMs = nowMs + 501
mode.onUpdate()
expect("single INACTIVE retries the move and cleans only after the car returns",
    #vehicleMoves == exitMoves + 3 and currentPosition == exitPose
        and not activePrefab and not builderOrigin and #returnAcks == exitAcks
        and #cleanupAcks == cleanupBeforeExit + 1 and cleanupAcks[#cleanupAcks].ticket == 4)
nowMs = nowMs + 1000
mode.onUpdate()
expect("departed client retries cleanup ACK after a missing server response",
    #cleanupAcks == cleanupBeforeExit + 2 and cleanupAcks[#cleanupAcks].ticket == 4)
callbacks.avalancheState({ active = false, phase = "INACTIVE", sequence = 22 })
nowMs = nowMs + 1000
mode.onUpdate()
expect("confirmed detached cleanup stops ACK retries", #cleanupAcks == cleanupBeforeExit + 2)

local function startRecoveryRound(id, sequence)
    callbacks.avalancheState(lobby(id, sequence, 0))
    local snapshot = lobby(id, sequence + 1, 0)
    snapshot.phase, snapshot.round, snapshot.hostID, snapshot.startCount = "ACTIVE", 1, 7, 1
    snapshot.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
    callbacks.avalancheState(snapshot)
    return runner.placeForRound(snapshot)
end
local beforeHostRecovery = #vehicleMoves
local hostRecoveryPosition = currentPosition
nowMs = 100000
local hostRecoveryPlaced = startRecoveryRound("watchdog-host-leave", 23)
local crossedFinish = runner.crossedFinish
runner.crossedFinish = function() return false end
local requestsBeforeHostLeave = stateRequests
nowMs = nowMs + 5000
mode.onUpdate()
expect("host-leave watchdog requests current state", stateRequests == requestsBeforeHostLeave + 1)
callbacks.avalancheState({ active = false, phase = "INACTIVE", sequence = 25,
    cleanupSessionId = "watchdog-host-leave", cleanupRound = 1, cleanupTicket = 7001,
    awaitingCleanup = true })
expect("recovered host-leave snapshot returns vehicle and acknowledges cleanup",
    hostRecoveryPlaced and #vehicleMoves == beforeHostRecovery + 2
        and currentPosition == hostRecoveryPosition and not activePrefab and not builderOrigin
        and cleanupAcks[#cleanupAcks].sessionId == "watchdog-host-leave"
        and cleanupAcks[#cleanupAcks].ticket == 7001)

local resultsReturnPosition = currentPosition
local resultsPlaced = startRecoveryRound("watchdog-results-timeout", 26)
local resultsSnapshot = lobby("watchdog-results-timeout", 28, 0)
resultsSnapshot.phase, resultsSnapshot.round = "RESULTS", 1
resultsSnapshot.participants = { { playerID = 7, playerName = "local player", status = "RACING" } }
currentVehicleAvailable = false
callbacks.avalancheState(resultsSnapshot)
local requestsBeforeTimeout = stateRequests
nowMs = nowMs + 5000
mode.onUpdate()
expect("RESULTS timeout watchdog requests state while return is unavailable",
    stateRequests == requestsBeforeTimeout + 1 and activePrefab == "beamjoy-avalanche-watchdog-results-timeout")
currentVehicleAvailable = true
callbacks.avalancheState({ active = false, phase = "INACTIVE", sequence = 29,
    cleanupSessionId = "watchdog-results-timeout", cleanupRound = 1, cleanupTicket = 7002,
    awaitingCleanup = true })
expect("timeout recovery returns vehicle before cleanup ACK",
    resultsPlaced and currentPosition == resultsReturnPosition and not activePrefab and not builderOrigin
        and cleanupAcks[#cleanupAcks].sessionId == "watchdog-results-timeout"
        and cleanupAcks[#cleanupAcks].ticket == 7002)
runner.crossedFinish = crossedFinish

local placeForRound, isTrackReady = runner.placeForRound, runner.isTrackReady
runner.placeForRound = function() return true end
runner.isTrackReady = function() return true end
local eventLobby = lobby("retry-events", 30, 0)
callbacks.avalancheState(eventLobby)
local eventCountdown = lobby("retry-events", 31, 0)
eventCountdown.phase, eventCountdown.round, eventCountdown.hostID = "COUNTDOWN", 3, 7
eventCountdown.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
callbacks.avalancheState(eventCountdown)
local readyBeforeRetry = #startReadyReports
mode.onUpdate()
local firstStartReady = startReadyReports[#startReadyReports]
nowMs = nowMs + 1000
mode.onUpdate()
expect("lost StartReady is retried for the same session and round",
    #startReadyReports == readyBeforeRetry + 2 and firstStartReady.round == 3
        and startReadyReports[#startReadyReports].round == 3)
local eventActive = lobby("retry-events", 32, 0)
eventActive.phase, eventActive.round, eventActive.hostID = "ACTIVE", 3, 7
eventActive.participants = eventCountdown.participants
callbacks.avalancheState(eventActive)
runner.crossedFinish = function() return true end
local finishBeforeRetry = #finishReports
mode.onUpdate()
local firstFinish = finishReports[#finishReports]
nowMs = nowMs + 1000
mode.onUpdate()
expect("lost Finish is retried with its original elapsed time",
    #finishReports == finishBeforeRetry + 2 and firstFinish.round == 3
        and finishReports[#finishReports].round == 3
        and finishReports[#finishReports].elapsed == firstFinish.elapsed)
local eventResults = lobby("retry-events", 33, 0)
eventResults.phase, eventResults.round = "RESULTS", 3
eventResults.participants = eventCountdown.participants
callbacks.avalancheState(eventResults)
local finishAfterResults = #finishReports
nowMs = nowMs + 5000
mode.onUpdate()
expect("confirmed RESULTS stops old Finish retries", #finishReports == finishAfterResults)
runner.placeForRound, runner.isTrackReady = placeForRound, isTrackReady

local afterRoundLeave = lobby("retry-events", 34, 0)
afterRoundLeave.round = 3
afterRoundLeave.participants = { { playerID = 7, playerName = "local player",
    status = "WAITING", membershipGeneration = 303 } }
callbacks.avalancheState(afterRoundLeave)
local leaveCountAfterRound = leaveRequests
local stateRequestsAfterRound = stateRequests
uiHandlers.BJAvalancheLeave("retry-events")
nowMs = nowMs + 1000
mode.onUpdate()
expect("post-round Leave retries after its INACTIVE response is lost", leaveRequests == leaveCountAfterRound + 2)
for _ = 1, 4 do
    nowMs = nowMs + 1000
    mode.onUpdate()
end
expect("post-round lost INACTIVE also triggers a bounded state request",
    leaveRequests == leaveCountAfterRound + 6 and stateRequests == stateRequestsAfterRound + 1)
callbacks.avalancheState({ active = false, phase = "INACTIVE", sequence = 35 })
local leaveCountAfterInactive, stateRequestsAfterInactive = leaveRequests, stateRequests
nowMs = nowMs + 5000
mode.onUpdate()
expect("confirmed post-round INACTIVE stops Leave and state retries",
    leaveRequests == leaveCountAfterInactive and stateRequests == stateRequestsAfterInactive)

;(function()
-- The authored incline surface can lag behind track load; a bounded poll may recover.
    mode.onServerLeave()
    propObjects, propRegistry, propSpawnOptions = {}, {}, {}
    beamjoy_vehicles.vehicles = propRegistry
    diagnosticSequence = diagnosticSequence + 1
    local delayed = lobby("surface-delayed-executed", diagnosticSequence, 0)
    delayed.phase, delayed.round, delayed.hostID, delayed.propOwnerID = "PREPARING", 1, 7, 7
    delayed.propPoolSize = 4
    delayed.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
    surfaceReadyAtMs = nowMs + 400
    propFault = "surface_delayed_success"
    callbacks.avalancheState(delayed)
    local waiting, waitResult = runner.updateProps(mode.state)
    expect("delayed surface stays pending before bounded retry", waiting == false
        and waitResult.code == "prop_sync_pending" and #propSpawnOptions == 0)
    nowMs = nowMs + 400
    runner.updateProps(mode.state)
    nowMs = nowMs + 500
    expect("surface recovery creates and settles the same four props", runner.updateProps(mode.state) == true
        and #propSpawnOptions == 4)
    mode.onServerLeave()
    propFault = nil

    diagnosticSequence = diagnosticSequence + 1
    local mismatch = lobby("surface-mismatch-executed", diagnosticSequence, 0)
    mismatch.phase, mismatch.round, mismatch.hostID, mismatch.propOwnerID = "PREPARING", 1, 7, 7
    mismatch.propPoolSize, mismatch.participants = 4, delayed.participants
    propFault = "surface_height_mismatch"
    callbacks.avalancheState(mismatch)
    local pendingMismatch, pendingReason = runner.updateProps(mode.state)
    expect("surface mismatch waits until bounded deadline", pendingMismatch == false
        and pendingReason.code == "prop_sync_pending")
    nowMs = nowMs + 1500
    local failedMismatch, failure = runner.updateProps(mode.state)
    expect("persistent surface mismatch rejects preparation", failedMismatch == false
        and failure.code == "prop_surface_height_mismatch" and failure.context.delta == 3
        and #propSpawnOptions == 4)
    propFault = nil
    mode.onServerLeave()
end)()

;(function()
-- Exercise the exact client pool-plan validator without spawning props. LOBBY snapshots
-- validate the plan but cannot enter preparation, keeping these failure cases side-effect free.
diagnosticSequence = diagnosticSequence + 1
local planLobby = lobby("pool-plan-diagnostics", diagnosticSequence, 0)
planLobby.participants = { { playerID = 7, playerName = "local player", status = "WAITING" } }
callbacks.avalancheState(planLobby)
local function poolPlanSnapshot(size)
    local state = {}
    for key, value in pairs(planLobby) do state[key] = value end
    state.poolSize, state.propPoolSize = size, size
    state.propOwnerID, state.hostID = 7, 7
    state.propCatalog = { { model = "rocks", config = "rock2", enabled = true } }
    state.poolPlan = {}
    for index = 1, size do
        state.poolPlan[index] = { index = index, ownerID = 7, model = "rocks", config = "rock2" }
    end
    return state
end
for _, size in ipairs({ 4, 8 }) do
    local validPlan = poolPlanSnapshot(size)
    local valid, result = runner.updateProps(validPlan)
    expect("a valid poolPlan of size " .. tostring(size) .. " passes validation", valid == true and result == nil)
end
local planCases = {
    { "declared_size_invalid", function(s) s.poolSize = 0 end },
    { "declared_size_mismatch", function(s) s.poolSize = 5 end },
    { "entry_invalid", function(s) s.poolPlan[1] = false end },
    { "index_invalid", function(s) s.poolPlan[1].index = 0 end },
    { "index_duplicate", function(s) s.poolPlan[2].index = 1 end },
    { "owner_not_participant", function(s) s.poolPlan[1].ownerID = 999 end },
    { "model_config_not_allowed", function(s) s.poolPlan[1].config = "unknown" end },
}
for _, case in ipairs(planCases) do
    local invalidPlan = poolPlanSnapshot(4)
    invalidPlan.phase = "PREPARING"
    case[2](invalidPlan)
    local valid, result = runner.updateProps(invalidPlan)
    expect("poolPlan validator diagnoses " .. case[1], valid == false and result
        and result.code == "prop_pool_plan_invalid" and result.context.reason == case[1]
        and result.context.poolPlanSummary ~= nil and result.context.participantIDs == "7"
        and result.context.enabledModelConfigs == "rocks/rock2")
end
local negativeAckState = poolPlanSnapshot(4)
negativeAckState.phase, negativeAckState.round = "PREPARING", 1
negativeAckState.sequence = planLobby.sequence + 1
negativeAckState.participants[1].status = "RACING"
negativeAckState.poolPlan[1].ownerID = 999
local reportsBeforeNegativeAck = #propReadyReports
callbacks.avalancheState(negativeAckState)
expect("invalid pool plan sends a negative readiness ACK with its stable reason",
    #propReadyReports == reportsBeforeNegativeAck + 1 and propReadyReports[#propReadyReports].ready == false
        and propReadyReports[#propReadyReports].diagnostic.context.reason == "owner_not_participant"
        and clientLogs[#clientLogs].message:find("stage=send_negative_readiness_ack", 1, true) ~= nil)
local enLocale = io.open(testsDir .. "/../BeamJoyClient/beamjoy_locales/en-US.json", "rb")
local ruLocale = io.open(testsDir .. "/../BeamJoyClient/beamjoy_locales/ru_RU.json", "rb")
local enLocaleText, ruLocaleText = enLocale:read("*a"), ruLocale:read("*a")
enLocale:close(); ruLocale:close()
expect("pool plan rejection has en-US and ru_RU translations",
    enLocaleText:find('"beamjoy.window.main.tabs.avalanche.errors.prop_pool_plan_invalid"', 1, true) ~= nil
        and ruLocaleText:find('"beamjoy.window.main.tabs.avalanche.errors.prop_pool_plan_invalid"', 1, true) ~= nil)
expect("reserve pad failure has en-US and ru_RU translations",
    enLocaleText:find('"beamjoy.window.main.tabs.avalanche.errors.pad_candidate_unavailable"', 1, true) ~= nil
        and ruLocaleText:find('"beamjoy.window.main.tabs.avalanche.errors.pad_candidate_unavailable"', 1, true) ~= nil)
mode.onServerLeave()

end)()
mode.onServerLeave()
print("All Avalanche client spatial regression checks passed.")
