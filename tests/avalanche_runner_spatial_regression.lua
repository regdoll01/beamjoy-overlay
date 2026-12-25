-- Verifies client routing and geometry contracts with mocked BeamNG APIs.
local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\\\][^/\\\\]+$") or "."
local clientDir = testsDir .. "/../BeamJoyClient/lua/ge/extensions/beamjoy/"
local builderOrigin, prefabOffset, activePrefab, segmentRise = nil, nil, nil, 0
local routeForwardX, routeForwardY = 0, 1
local segmentWidth, propFault, playerVehicleReads = 20, nil, 0
local vec3Calls = 0
local surfaceQueryCalls = 0
local spawnCallsThisBatch = 0
local propQueueReleaseCalls = 0
local propDeleteFailures = 0
local propDeleteCalls = 0
local padMock = {
    materials = {}, activeMeshes = {}, collidableMeshes = {}, missionGroup = {},
    createCalls = 0, meshCreateCalls = 0, deleteCalls = 0, reloadCalls = 0,
    fault = nil, customTriggers = nil, realisticTerrain = false,
    denseCount = nil, denseStep = 1.32, startX = 200, startY = 0, startZ = 250,
}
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
    local startX, startY, startZ = padMock.startX, padMock.startY, padMock.startZ
    local trackLen = padMock.denseCount and (padMock.denseCount - 1) * padMock.denseStep or 100
    return {
        length = trackLen,
        beamjoyLayout = {
            spawns = { { x = startX + routeForwardX * 3, y = startY + routeForwardY * 3, z = startZ } },
            finish = { x = startX + routeForwardX * trackLen, y = startY + routeForwardY * trackLen,
                z = startZ + segmentRise, width = 20, height = 6 },
        },
        subTrackPositions = { { x = startX / 4, y = startY, z = startZ, hdg = 0 } },
        subPieces = { { { piece = "init" }, { piece = "freeForward", length = trackLen } } },
    }
end
local function makeSegment()
    if padMock.denseCount then
        local pts = {}
        local count = padMock.denseCount
        local trackLen = (count - 1) * padMock.denseStep
        for i = 1, count do
            local prog = (i - 1) * padMock.denseStep
            pts[i] = {
                position = {
                    x = builderOrigin + routeForwardX * prog,
                    y = padMock.startY + routeForwardY * prog,
                    z = padMock.startZ + (prog / trackLen) * segmentRise,
                },
                width = segmentWidth,
            }
        end
        return { index = 2, points = pts }
    end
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
vec3 = function(x, y, z)
    vec3Calls = vec3Calls + 1
    if type(x) == "table" then return { x = x.x, y = x.y, z = x.z } end
    return { x = x, y = y, z = z }
end
padMock.rebuildCollidable = function()
    padMock.collidableMeshes = {}
    for _, mesh in ipairs(padMock.activeMeshes) do
        if mesh.registered and not mesh.deleted and mesh.lods and mesh.pos then
            padMock.collidableMeshes[#padMock.collidableMeshes + 1] = mesh
        end
    end
end
padMock.surfaceAt = function(point)
    for _, mesh in ipairs(padMock.collidableMeshes) do
        local sub = mesh.lods and mesh.lods[1] and mesh.lods[1][1]
        if sub and sub.verts and #sub.verts >= 4 and mesh.pos and point.z >= mesh.pos.z - 0.05 then
            local p0, p1, p3 = sub.verts[1], sub.verts[2], sub.verts[4]
            local axX, axY = p0.x - p1.x, p0.y - p1.y
            local axLen = math.sqrt(axX * axX + axY * axY)
            local ayX, ayY = p3.x - p0.x, p3.y - p0.y
            local ayLen = math.sqrt(ayX * ayX + ayY * ayY)
            if axLen > 0 and ayLen > 0 then
                local dx, dy = point.x - mesh.pos.x, point.y - mesh.pos.y
                local u = math.abs(dx * (axX / axLen) + dy * (axY / axLen))
                local v = math.abs(dx * (ayX / ayLen) + dy * (ayY / ayLen))
                if u <= axLen * 0.5 + 1e-4 and v <= ayLen * 0.5 + 1e-4 then
                    return mesh.pos.z
                end
            end
        end
    end
end
simObjectExists = function(obj) return type(obj) == "table" and not obj.deleted end
createObject = function(className)
    if className == "Material" then
        if padMock.fault == "create_material_nil" then return nil end
        local mat = { fields = {}, className = "Material" }
        function mat:setField(key, idx, value) self.fields[key .. ":" .. tostring(idx)] = value end
        function mat:registerObject(name)
            if padMock.fault == "register_material_failed" then return false end
            self.name = name
            padMock.materials[name] = self
            return true
        end
        function mat:delete() self.deleted = true end
        return mat
    elseif className == "ProceduralMesh" then
        padMock.createCalls = padMock.createCalls + 1
        if padMock.fault == "create_object_nil" then return nil end
        local mesh = { className = "ProceduralMesh", deleted = false }
        function mesh:registerObject()
            if padMock.fault == "register_mesh_failed" then return false end
            self.registered = true
            padMock.activeMeshes[#padMock.activeMeshes + 1] = self
            return true
        end
        function mesh:createMesh(lods)
            padMock.meshCreateCalls = padMock.meshCreateCalls + 1
            if padMock.fault == "create_mesh_failed" then return false end
            if padMock.fault == "create_mesh_error" then error("createMesh failed") end
            self.lods = lods
            return true
        end
        function mesh:setPosition(pos) self.pos = { x = pos.x, y = pos.y, z = pos.z } end
        function mesh:getClassName() return "ProceduralMesh" end
        function mesh:delete()
            if padMock.fault == "delete_mesh_failed" then return false end
            padMock.deleteCalls = padMock.deleteCalls + 1
            self.deleted = true
            return true
        end
        return mesh
    end
end
be = {
    reloadCollision = function()
        if padMock.fault == "reload_collision_failed" then return false end
        padMock.reloadCalls = padMock.reloadCalls + 1
        padMock.rebuildCollidable()
        return true
    end,
}
scenetree = { findObject = function(name)
    if name == "MissionGroup" then
        return { addObject = function(_, obj) padMock.missionGroup[obj] = true end }
    end
    if padMock.materials[name] and not padMock.materials[name].deleted then return padMock.materials[name] end
    if name ~= "avalancheResetTrigger" and name ~= "avalancheResetTrigger1" then return nil end
    assert(activePrefab)
    if padMock.customTriggers and padMock.customTriggers[name] then return padMock.customTriggers[name] end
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

beamjoy_avalancheDiagnostics = dofile(clientDir .. "avalancheDiagnostics.lua")
beamjoy_avalanchePlacement = dofile(clientDir .. "avalanchePlacement.lua")
beamjoy_avalanchePropGhost = dofile(clientDir .. "avalanchePropGhost.lua")
beamjoy_avalanchePropPool = dofile(clientDir .. "avalanchePropPool.lua")
beamjoy_avalanchePropCycle = dofile(clientDir .. "avalanchePropCycle.lua")
local runner = dofile(clientDir .. "avalancheRunner.lua")
do
local catalog = dofile(testsDir .. "/../BeamJoyServer/services/avalancheCatalog.lua")
expect("rock speeds are track specific while steel coil and profile speeds stay unchanged",
    catalog.find("rocks", "rock7").releaseSpeedByTrack.Bumps == 22
        and catalog.find("rocks", "rock7").releaseSpeedByTrack["Straight Up"] == 26
        and catalog.find("rocks", "rock2").releaseSpeedByTrack.Bumps == 26
        and catalog.find("rocks", "rock2").releaseSpeedByTrack["Straight Up"] == 28
        and catalog.find("rocks", "rock2").verifiedTracks.Bumps == false
        and catalog.find("rocks", "rock2").status == "limited"
        and catalog.find("steel_coil", "2ton_brass").releaseSpeedByTrack == nil
        and catalog.find("steel_coil", "2ton_alu").releaseSpeedByTrack == nil
        and catalog.profiles.Bumps.releaseSpeed == 12
        and catalog.profiles["Straight Up"].releaseSpeed == 18
        and catalog.profiles["Straight Up"].releaseVelocity.x == 4.096)
end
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
local pendingDiagnostic = beamjoy_avalancheDiagnostics.diagnostic
assert(type(pendingDiagnostic) == "function", "runner diagnostic helper must remain reachable for its regression")
do
    local boundedPadLandingOffset = findUpvalue(beamjoy_avalanchePropPool.prepare, "boundedPadLandingOffset")
    assert(type(boundedPadLandingOffset) == "function")
    expect("landing offset clamps negative and oversized values and rejects non-finite values",
        boundedPadLandingOffset(-0.1) == 0 and boundedPadLandingOffset(0.5) == 0.25
            and boundedPadLandingOffset(0 / 0) == nil and boundedPadLandingOffset(math.huge) == nil)
end
;(function()
    local reservePadPoints = beamjoy_avalanchePlacement.reservePadPoints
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
;(function()
    local reservePadPoints = beamjoy_avalanchePlacement.reservePadPoints
    local originalBe, originalVec3, originalCreateObject = be, vec3, createObject
    local originalActivePrefab = activePrefab
    vec3 = function(x, y, z) return { x = x, y = y, z = z } end
    local function makeDenseSamples(count, step, startZ, risePerSample)
        local samples = {}
        for i = 1, count do
            samples[i] = {
                progress = (i - 1) * step,
                z = startZ + (i - 1) * risePerSample,
                width = 20,
            }
        end
        return samples
    end
    local createPadMesh = beamjoy_avalanchePlacement.createPadMesh
    local choosePadSpec = beamjoy_avalanchePlacement.choosePadSpec
    assert(type(createPadMesh) == "function" and type(choosePadSpec) == "function")
    for _, arenaOffsetX in ipairs({ 0, 2600 }) do
        local startZ = arenaOffsetX == 0 and 250 or 640.57
        local denseSamples = makeDenseSamples(arenaOffsetX == 0 and 586 or 427, 1.32, startZ, 0.34)
        local denseRoute = {
            start = { x = 200 + arenaOffsetX, y = 0, z = startZ },
            forward = { x = 0, y = 1 },
            width = 20,
            length = denseSamples[#denseSamples].progress,
            samples = denseSamples,
        }
        padMock.activeMeshes, padMock.collidableMeshes = {}, {}
        be = {
            reloadCollision = function()
                padMock.reloadCalls = padMock.reloadCalls + 1
                padMock.rebuildCollidable()
                return true
            end,
            getSurfaceHeightBelow = function(_, point)
                local padZ = padMock.surfaceAt(point)
                if padZ then return padZ end
                local onTrack = math.abs(point.x - (200 + arenaOffsetX)) <= 10
                    and point.y >= 0 and point.y <= denseRoute.length
                if onTrack then return startZ + (point.y / denseRoute.length) * 200 end
                if arenaOffsetX == 0 then return 132.5 end
                return nil
            end,
        }
        local missingPads, missingErr = reservePadPoints(denseRoute, arenaOffsetX, 4)
        expect("missing reserve pad surface fails closed at offsetX=" .. arenaOffsetX,
            missingPads == nil and missingErr == "pad_candidate_unavailable")
        local padSpec = choosePadSpec(denseRoute, arenaOffsetX)
        local padMesh = padSpec and createPadMesh(padSpec)
        assert(padMesh, "padMesh must be created for dense spline test")
        for _, poolSize in ipairs({ 1, 4, 12 }) do
            local pads, err = reservePadPoints(denseRoute, arenaOffsetX, poolSize, padSpec)
            expect("dense spline samples support poolSize=" .. poolSize .. " at offsetX=" .. arenaOffsetX
                .. " via ProceduralMesh pad", pads ~= nil and #pads == poolSize and err == nil)
        end
        padMesh:delete()
        be:reloadCollision()
    end
    padMock.activeMeshes, padMock.collidableMeshes = {}, {}
    activePrefab = originalActivePrefab
    be, vec3, createObject = originalBe, originalVec3, originalCreateObject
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

do
    local report = findUpvalue(mode.onUpdate, "updatePropsAndReport")
    assert(type(report) == "function")
    local previousState, previousUpdate, previousReady = mode.state, runner.updateProps, runner.isTrackReady
    mode.state = { active = true, sessionId = "pending-pad-throttle", round = 1, epoch = 1,
        poolGeneration = 1, phase = "PREPARING", trackId = "Bumps",
        participants = { { playerID = 7, playerName = "local player" } },
        poolPlan = { { ownerID = 7, status = "REGISTERED" } } }
    runner.isTrackReady = function() return true end
    local pending = { reason = "prop_pad_unstable", stage = "cycle_reset", cycle = 2,
        vid = 42, index = 1 }
    runner.updateProps = function()
        return false, { code = "prop_sync_pending", context = pending }
    end
    local beforeLogs, beforeReports = #clientLogs, #propReadyReports
    local function counts()
        local logs, reports = 0, 0
        for i = beforeLogs + 1, #clientLogs do
            if clientLogs[i].message:find("prop preparation pending", 1, true) then logs = logs + 1 end
        end
        for i = beforeReports + 1, #propReadyReports do
            if propReadyReports[i].ready == "pending" then reports = reports + 1 end
        end
        return logs, reports
    end
    nowMs = nowMs + 10
    report()
    pending = { reason = "prop_pad_control_pending", stage = "pad_dwell", cycle = 3,
        vid = 42, index = 1 }
    report()
    local oneLog, oneReport = counts()
    expect("changing transient reason and stage on one slot cannot bypass its window",
        oneLog == 1 and oneReport == 1)
    pending = { reason = "prop_pad_unstable", stage = "cycle_reset", cycle = 2,
        vid = 43, index = 2 }
    report()
    local twoLogs, twoReports = counts()
    expect("another VID and slot has an independent first diagnostic",
        twoLogs == 2 and twoReports == 2)
    for i = 1, 20 do
        nowMs = nowMs + 50
        pending = { reason = i % 2 == 0 and "prop_pad_unstable" or "prop_pad_control_pending",
            stage = i % 2 == 0 and "cycle_reset" or "pad_dwell", cycle = i,
            vid = i % 2 == 0 and 42 or 43, index = i % 2 == 0 and 1 or 2 }
        report()
    end
    local throttledLogs, throttledReports = counts()
    expect("alternating pads and reasons cannot reset either 2000 ms window",
        throttledLogs == 2 and throttledReports == 2)
    nowMs = nowMs + 1000
    pending = { reason = "prop_pad_unstable", stage = "cycle_reset", cycle = 5,
        vid = 42, index = 1 }
    report()
    local repeatedLogs, repeatedReports = counts()
    expect("one repeated pending diagnostic passes after 2000 ms",
        repeatedLogs == 3 and repeatedReports == 3)
    report()
    local suppressedLogs, suppressedReports = counts()
    expect("immediate retry after the repeat is suppressed", suppressedLogs == 3 and suppressedReports == 3)
    runner.updateProps = function()
        return false, { code = "prop_cycle_reset_timeout", context = { reason = "reset_ack_timeout" } }
    end
    report()
    expect("terminal cycle reset timeout logs immediately",
        clientLogs[#clientLogs].level == "E"
            and clientLogs[#clientLogs].message:find("prop_cycle_reset_timeout", 1, true) ~= nil)
    mode.state, runner.updateProps, runner.isTrackReady = previousState, previousUpdate, previousReady
end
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
    reloadCollision = function()
        if padMock.fault == "reload_collision_failed" then return false end
        padMock.reloadCalls = padMock.reloadCalls + 1
        padMock.rebuildCollidable()
        return true
    end,
    getSurfaceHeightBelow = function(_, point) return padMock.surfaceAt(point) or (point.z - 5) end,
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
    setVehiclePositionRotation = function(veh, position, direction, up, options)
        vehicleMoves[#vehicleMoves + 1] = { vehicle = veh, position = position,
            direction = direction, up = up, options = options }
        if propFault == "release_transform_failed" and veh.jbeam == "rocks" then
            return false
        end
        if ignoreNextVehicleMove then
            ignoreNextVehicleMove = false
            return
        end
        if veh.jbeam == "rocks" then
            -- BeamNG rock2 reports a settled origin 0.68 m below the requested pad transform.
            veh.position = veh.padSpawnTarget and position.x == veh.padSpawnTarget.x
                and position.y == veh.padSpawnTarget.y
                and math.abs(position.z - veh.padSpawnTarget.z) < 0.001
                and vector(position.x, position.y, position.z - 0.68) or position
        else
            veh.position = position
            currentPosition, currentDirection, currentUp = position, direction, up
        end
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
    reloadCollision = function()
        if padMock.fault == "reload_collision_failed" then return false end
        padMock.reloadCalls = padMock.reloadCalls + 1
        padMock.rebuildCollidable()
        return true
    end,
    getSurfaceHeightBelow = function(_, point)
        surfaceQueryCalls = surfaceQueryCalls + 1
        if propFault == "surface_query_failed" then error("surface query rejected") end
        if propFault == "incline_surface_query_failed"
            and math.abs(point.x - (200 + (prefabOffset or 0))) <= 15 then
            error("surface query rejected")
        end
        if propFault == "surface_height_invalid" then return "unknown" end
        if propFault == "incline_surface_height_invalid"
            and math.abs(point.x - (200 + (prefabOffset or 0))) <= 15 then
            return "unknown"
        end
        if propFault == "surface_height_mismatch" then
            return padMock.surfaceAt(point) or (point.z - 2)
        end
        if propFault == "surface_delayed_success" then
            if nowMs < surfaceReadyAtMs then return point.z - 350 end
            return padMock.surfaceAt(point) or (point.z - 5)
        end
        local padZ = padMock.surfaceAt(point)
        if padZ then return padZ end
        if padMock.realisticTerrain then
            local offset = prefabOffset or 0
            local startX = padMock.startX + offset
            local startY, startZ = padMock.startY, padMock.startZ
            local dx, dy = point.x - startX, point.y - startY
            local proj = dx * routeForwardX + dy * routeForwardY
            local lat = math.abs(dx * routeForwardY - dy * routeForwardX)
            local trackLen = padMock.denseCount and ((padMock.denseCount - 1) * padMock.denseStep) or 100
            if proj >= -1 and proj <= trackLen + 1 and lat <= segmentWidth * 0.5 + 0.5 then
                return startZ + (math.max(0, math.min(trackLen, proj)) / trackLen) * segmentRise
            end
            if padMock.localTerrainZ then return padMock.localTerrainZ end
            if offset == 0 then return 132.5 end
            return nil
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
quatFromDir = function(direction, up)
    if propFault == "transform_failed" then error("transform vector failed") end
    return { direction = direction, up = up }
end
local denyPropSpawn, holdPropDeletion, fallbackSpawnCalls = false, false, 0
local propVIDBase, deferPropRegistry = 100, false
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
    local vid = propVIDBase + #propSpawnOptions + 1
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
            if propFault == "release_ack_command_failed" and command:find("onPropReleaseAck", 1, true) then
                error("Lua release ACK command rejected")
            end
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
    object.padSpawnTarget = options.pos
    object.position = vector(options.pos.x, options.pos.y,
        options.pos.z - (model == "steel_coil" and 0.02 or 0.68))
    object.velocity = vector(0, 0, 0)
    propObjects[vid] = object
    if not deferPropRegistry then
        propRegistry[vid] = { isLocal = true, type = "prop", veh = object, ownerID = 7,
            serverVID = "7-" .. tostring(vid), remoteVID = vid }
    end
    propSpawnOptions[#propSpawnOptions + 1] = options
    return object
end }
local function confirmReleaseAck(index)
    local pendingAck = pendingReleaseAcks[index]
    assert(pendingAck, "scheduled release must queue an ACK")
    pendingAck.object.veThawed = true
    local callbackTarget = releaseAckTargets[pendingAck.target]
    return callbackTarget and callbackTarget.onPropReleaseAck(pendingAck.vid, pendingAck.token,
        pendingAck.round, pendingAck.epoch, pendingAck.cycle)
end
;(function()
    local stableOnPad = beamjoy_avalanchePropPool.stableOnPad
    assert(type(stableOnPad) == "function")
    local position = vector(10, 20, 265)
    local velocity = vector(0, 0, 0)
    local object = { getPosition = function() return position end,
        getVelocity = function() return velocity end }
    local entry = { padPoint = { x = 10, y = 20, z = 265.68, surfaceZ = 265 } }
    expect("settled rock2 starts pad dwell at measured surface",
        stableOnPad(entry, object, 1000) == nil and entry.padStableSinceMs == 1000)
    position.z = 265.2
    expect("small vertical landing motion keeps pad dwell",
        stableOnPad(entry, object, 1250) == nil and entry.padStableSinceMs == 1000)
    position.z = 265
    expect("surface origin completes pad dwell despite elevated spawn transform",
        stableOnPad(entry, object, 1500) == true)
    for _, bad in ipairs({
        { name = "below surface", z = 264.74 },
        { name = "above surface", z = 265.36 },
        { name = "still at spawn height", z = 265.68 },
        { name = "outside horizontal radius", x = 10.351 },
        { name = "moving on pad", speed = 0.051 },
    }) do
        entry.padStableSinceMs, entry.lastPadSampleMs = 1000, 1500
        position = vector(bad.x or 10, 20, bad.z or 265)
        velocity = vector(bad.speed or 0, 0, 0)
        local stable, reason = stableOnPad(entry, object, 1750)
        expect(bad.name .. " invalidates pad dwell",
            stable == nil and reason == "prop_pad_unstable"
                and entry.padStableSinceMs == nil and entry.lastPadSampleMs == nil)
    end
    position, velocity = vector(10, 20, 265), vector(0, 0, 0)
    expect("return to pad restarts full dwell", stableOnPad(entry, object, 2000) == nil
        and stableOnPad(entry, object, 2499) == nil and stableOnPad(entry, object, 2500) == true)
    entry.padReferenceHeight = 0.56
    position.z = 265.56
    entry.padStableSinceMs, entry.lastPadSampleMs = nil, nil
    expect("steel coil reference at its measured half-height settles on pad",
        stableOnPad(entry, object, 2600) == nil and stableOnPad(entry, object, 3100) == true)
    entry.padReferenceHeight = nil
    position.z, velocity = 265, vector(0.051, 0, 0)
    local rockStable, rockReason = stableOnPad(entry, object, 3200)
    expect("rock2 keeps the strict 0.05 m/s pad speed limit",
        rockStable == nil and rockReason == "prop_pad_unstable")
    velocity = vector(0, 0, 0)
    entry.padPoint.surfaceZ = nil
    position.z = 265.68
    entry.padStableSinceMs, entry.lastPadSampleMs = nil, nil
    expect("legacy pad without measured surface retains transform Z comparison",
        stableOnPad(entry, object, 3000) == nil and entry.padStableSinceMs == 3000)
end)()
local countdown = lobby("props", 37, 0)
countdown.phase, countdown.round, countdown.hostID, countdown.propOwnerID = "COUNTDOWN", 1, 7, 7
countdown.propPoolSize, countdown.poolSize, countdown.poolGeneration = 4, 4, 1
countdown.startCount = 1
countdown.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
countdown.propCatalog = { { model = "rocks", config = "rock2", enabled = true } }
countdown.poolPlan = {}
for index = 1, 4 do
    countdown.poolPlan[index] = { index = index, ownerID = 7, model = "rocks", config = "rock2",
        status = "PLANNED", generation = 1, sessionId = countdown.sessionId, round = 1, planEpoch = countdown.epoch }
end
local function testPoolPlan(state)
    state.poolSize, state.poolGeneration = state.propPoolSize, 1
    state.propCatalog, state.poolPlan = countdown.propCatalog, {}
    for index = 1, state.poolSize do
        state.poolPlan[index] = { index = index, ownerID = 7, model = "rocks", config = "rock2",
            status = "PLANNED", generation = 1, sessionId = state.sessionId,
            round = state.round, planEpoch = state.epoch }
    end
end
local function registerTestPool(state)
    for index, item in ipairs(state.poolPlan) do
        local vid = propVIDBase + index
        item.networkVID, item.status = vid, "HELD"
        propRegistry[vid].serverVID = "7-" .. tostring(vid)
        propRegistry[vid].remoteVID = vid
        propRegistry[vid].vid = vid
    end
end
propFault = "selector_fallback_after_hook"
spawnCallsThisBatch = 0
local readyReportsBeforeUnverifiableHold = #propReadyReports
callbacks.avalancheState(countdown)
expect("cap=1 nil after the allowed hook uses the base wrapper for the exact four props",
    #propSpawnOptions == 4 and #freezeCommands == 0 and fallbackSpawnCalls == 1
        and #propReadyReports == readyReportsBeforeUnverifiableHold + 1
        and propReadyReports[#propReadyReports].ready == "pending")
expect("system prop authorization does not cover a user config or model", (function()
    local wrongConfig, wrongModel = { state = true }, { state = true }
    mode.onBJRequestCanSpawnVehicle(wrongConfig, "rocks", "user-config")
    mode.onBJRequestCanSpawnVehicle(wrongModel, "unknown_model", "rock2")
    return wrongConfig.state == false and wrongModel.state == false
end)())
propFault = nil
;(function()
    local initialVIDs = {}
    for vid, object in pairs(propObjects) do
        initialVIDs[#initialVIDs + 1] = vid
        expect("reserved prop is beside the route", math.abs(object.position.x - 200) > segmentWidth / 2)
    end
    table.sort(initialVIDs)
    runnerRegressions.replicaState = { poolPlan = {}, phase = "PREPARING", sessionId = countdown.sessionId,
        round = countdown.round, epoch = 1 }
    for index, vid in ipairs(initialVIDs) do
        local registry = propRegistry[vid]
        runnerRegressions.replicaState.poolPlan[index] = {
            ownerID = 7, networkVID = registry.remoteVID, status = "HELD",
        }
        countdown.poolPlan[index].networkVID = registry.remoteVID
        countdown.poolPlan[index].status = "HELD"
    end
    expect("real ownerID-vehicleID serverVID strings satisfy exact replica registration",
        #runnerRegressions.replicaState.poolPlan == 4 and runner.poolReplicasReady(runnerRegressions.replicaState))
    runnerRegressions.firstReplica = propRegistry[runnerRegressions.replicaState.poolPlan[1].networkVID]
    runnerRegressions.realServerVID = runnerRegressions.firstReplica.serverVID
    runnerRegressions.firstReplica.serverVID = runnerRegressions.firstReplica.remoteVID
    expect("numeric serverVID with matching owner and network ID confirms a replica",
        runner.poolReplicasReady(runnerRegressions.replicaState))
    runnerRegressions.firstReplica.serverVID = runnerRegressions.realServerVID

    runnerRegressions.deferParticipantHoldAck = true
    runnerRegressions.readyReportsBeforeHold = #startReadyReports
    runnerRegressions.vehicleMovesBeforeHold = #vehicleMoves
    mode.onUpdate()
    expect("participant cannot report startReady before its freeze ACK",
        #startReadyReports == runnerRegressions.readyReportsBeforeHold
            and #runnerRegressions.pendingParticipantHoldAcks > 0
            and baseVehicle.froze == "1" and #vehicleMoves == runnerRegressions.vehicleMovesBeforeHold)
    runnerRegressions.pendingHold = runnerRegressions.pendingParticipantHoldAcks[#runnerRegressions.pendingParticipantHoldAcks]
    runnerRegressions.deferParticipantHoldAck = false
    expect("participant freeze ACK is tied to local VID and round",
        not mode.onParticipantHoldAck(runnerRegressions.pendingHold.vid, runnerRegressions.pendingHold.token,
            runnerRegressions.pendingHold.round, runnerRegressions.pendingHold.epoch, "stale-session")
            and not mode.onParticipantHoldAck(runnerRegressions.pendingHold.vid, runnerRegressions.pendingHold.token,
                runnerRegressions.pendingHold.round + 1, runnerRegressions.pendingHold.epoch,
                runnerRegressions.pendingHold.sessionId)
            and not mode.onParticipantHoldAck(runnerRegressions.pendingHold.vid, runnerRegressions.pendingHold.token,
                runnerRegressions.pendingHold.round, runnerRegressions.pendingHold.epoch + 1,
                runnerRegressions.pendingHold.sessionId)
            and not mode.onParticipantHoldAck(runnerRegressions.pendingHold.vid + 1, runnerRegressions.pendingHold.token,
                runnerRegressions.pendingHold.round, runnerRegressions.pendingHold.epoch,
                runnerRegressions.pendingHold.sessionId))
    expect("participant freeze ACK is tied to the exact session/round/epoch/VID",
        mode.onParticipantHoldAck(runnerRegressions.pendingHold.vid, runnerRegressions.pendingHold.token,
            runnerRegressions.pendingHold.round, runnerRegressions.pendingHold.epoch,
            runnerRegressions.pendingHold.sessionId))
    mode.onUpdate()
    expect("participant reports startReady only after freeze confirmation and placement",
        #startReadyReports == runnerRegressions.readyReportsBeforeHold + 1 and baseVehicle.froze == "1")

    local pending, pendingStatus = runner.updateProps(countdown)
    expect("pad control interval blocks early ACK", pending == false and pendingStatus.code == "prop_sync_pending")
    nowMs = nowMs + 500
    expect("stable registered pool is ready", runner.updateProps(countdown) == true)
    surfaceQueryCalls = 0
    propFault = "surface_query_failed"
    expect("COUNTDOWN with fixed pads does not re-query reserve pad surface",
        runner.updateProps(countdown) == true and surfaceQueryCalls == 0)
    propFault = nil

    local activeProps = lobby("props", 38, 0)
    activeProps.phase, activeProps.round, activeProps.hostID, activeProps.propOwnerID = "ACTIVE", 1, 7, 7
    activeProps.propPoolSize, activeProps.poolSize, activeProps.poolGeneration = 4, 4, 1
    activeProps.releaseInterval = 1
    activeProps.participants = countdown.participants
    activeProps.propCatalog = countdown.propCatalog
    local deadlineStartNow = nowMs
    activeProps.serverTime = 1000
    activeProps.poolPlan = {}
    for index, vid in ipairs(initialVIDs) do
        activeProps.poolPlan[index] = {
            index = index, ownerID = 7, networkVID = vid, status = "HELD",
            model = "rocks", config = "rock2", releaseAt = 1008 + index,
            generation = 1, sessionId = activeProps.sessionId, round = 1, planEpoch = activeProps.epoch,
        }
    end
    activeProps.poolPlan[1].releaseAt = 1000
    surfaceQueryCalls = 0
    propFault = "surface_query_failed"
    callbacks.avalancheState(activeProps)
    expect("ACTIVE with fixed pads skips reserve pad surface queries", surfaceQueryCalls == 0)
    propFault = nil
    expect("participant hold is released only after the authoritative ACTIVE snapshot", baseVehicle.froze == "0")
    expect("ACTIVE starts the session release schedule without an early impulse",
        #releaseImpulses == 0 and #pendingReleaseAcks == 1)
    expect("queued VE ACK targets the active mode callback", pendingReleaseAcks[1].target == "beamjoy_avalanche")
    expect("release moves exact registered object before impulse", pendingReleaseAcks[1].vid == initialVIDs[1])
    confirmReleaseAck(1)
    expect("the first prop receives its own impulse immediately after its release ACK", #releaseImpulses == 1)
    local staleTokenAck = pendingReleaseAcks[1]
    expect("stale release token is ignored without rejecting the valid attempt",
        not mode.onPropReleaseAck(staleTokenAck.vid, staleTokenAck.token + 1))
    staleTokenAck.object.position = vector(1000, 1000, 500)
    expect("duplicate accepted VE ACK before pool release is idempotent", confirmReleaseAck(1)
        and #releaseImpulses == 1)
    runner.updateProps(activeProps)
    expect("one prop release does not wait for ACKs from the rest of the pool", #releaseImpulses == 1)
    nowMs = deadlineStartNow + 9999
    runner.updateProps(activeProps)
    expect("stale unchanged serverTime keeps the next slot held until its deadline",
        #pendingReleaseAcks == 1 and #releaseImpulses == 1)
    local beforeDeadlineSnapshot = {}
    for key, value in pairs(activeProps) do beforeDeadlineSnapshot[key] = value end
    beforeDeadlineSnapshot.sequence = beforeDeadlineSnapshot.sequence + 1
    beforeDeadlineSnapshot.serverTime = 1005
    callbacks.avalancheState(beforeDeadlineSnapshot)
    expect("new pre-boundary server snapshot does not release early or queue twice",
        #pendingReleaseAcks == 1 and #releaseImpulses == 1)
    nowMs = deadlineStartNow + 10000
    runner.updateProps(activeProps)
    nowMs = nowMs + 500
    runner.updateProps(activeProps)
    expect("stale server snapshot releases the next prop at its local deadline", #pendingReleaseAcks == 2)
    confirmReleaseAck(2)
    local boundarySnapshot = {}
    for key, value in pairs(activeProps) do boundarySnapshot[key] = value end
    boundarySnapshot.sequence = boundarySnapshot.sequence + 1
    boundarySnapshot.serverTime = activeProps.poolPlan[3].releaseAt
    runner.updateProps(boundarySnapshot)
    nowMs = nowMs + 500
    runner.updateProps(boundarySnapshot)
    expect("snapshot at the next release boundary releases immediately", #pendingReleaseAcks == 3)
    confirmReleaseAck(3)
    runner.updateProps(boundarySnapshot)
    expect("duplicate boundary update and ACK leave one release per slot",
        #pendingReleaseAcks == 3 and #releaseImpulses == 3)
    nowMs = deadlineStartNow + 11500
    runner.updateProps(activeProps)
    nowMs = nowMs + 500
    runner.updateProps(activeProps)
    expect("later slot honors deadline reconciled from the boundary snapshot", #pendingReleaseAcks == 4)
    confirmReleaseAck(4)
    nowMs = deadlineStartNow
    runner.updateProps(activeProps)
    local allReleased, horizontalPadOrientation = true, true
    for _, options in ipairs(propSpawnOptions) do
        if not options.rot or not options.rot.up or options.rot.up.x ~= 0
            or options.rot.up.y ~= 0 or options.rot.up.z ~= 1
            or not options.rot.direction or options.rot.direction.y >= 0 then
            horizontalPadOrientation = false
        end
    end
    for _, object in pairs(propObjects) do
        if not object.veThawed then allReleased = false end
    end
    expect("Bumps profile spawns horizontally on reserve pad and releases with 12 m/s downhill impulse",
        allReleased and horizontalPadOrientation and #releaseImpulses == 4
            and releaseImpulses[1].object.jbeam == "rocks" and releaseImpulses[1].object ~= baseVehicle
            and releaseImpulses[1].scale == 1 and releaseImpulses[1].refNodeId == 42
            and releaseImpulses[1].vx == 0 and releaseImpulses[1].vy == -12
            and releaseImpulses[1].vz == 0)

    holdPropDeletion = true
    local propResults = lobby("props", 40, 0)
    propResults.phase, propResults.round, propResults.participants = "RESULTS", 1, countdown.participants
    callbacks.avalancheState(propResults)
    local propLobby = lobby("props", 41, 0)
    propLobby.round = 1
    propLobby.cleanupSessionId, propLobby.cleanupRound, propLobby.cleanupTicket = "props", 1, 2
    local acksBeforePropDeletion = #cleanupAcks
    callbacks.avalancheState(propLobby)
    expect("clean geometry alone cannot ACK while the engine still holds retired props",
        not activePrefab and not builderOrigin and next(propObjects) and #cleanupAcks == acksBeforePropDeletion)
    holdPropDeletion = false
    nowMs = nowMs + 251
    mode.onUpdate()
    expect("cleanup ACK follows confirmed prop removal as well as geometry removal",
        not next(propObjects) and #cleanupAcks == acksBeforePropDeletion + 1)
    mode.onServerLeave()
end)()
propObjects, propRegistry, propSpawnOptions, pendingReleaseAcks, releaseImpulses = {}, {}, {}, {}, {}
beamjoy_vehicles.vehicles = propRegistry
;(function()
    diagnosticSequence = diagnosticSequence + 1
    local preparing = lobby("pad-cycle", diagnosticSequence, 0)
    preparing.phase, preparing.round, preparing.hostID, preparing.propOwnerID = "PREPARING", 1, 7, 7
    preparing.propPoolSize, preparing.participants = 4, countdown.participants
    preparing.poolSize, preparing.poolGeneration = 4, 1
    preparing.propCatalog, preparing.poolPlan = countdown.propCatalog, {}
    for index = 1, 4 do
        preparing.poolPlan[index] = { index = index, ownerID = 7, model = "rocks", config = "rock2",
            status = "PLANNED", generation = 1, sessionId = preparing.sessionId,
            round = 1, planEpoch = preparing.epoch }
    end
    callbacks.avalancheState(preparing)
    expect("ProceduralMesh spawn requests elevated transform but rock2 rests at surface",
        #propSpawnOptions == 4 and math.abs(propSpawnOptions[1].pos.z
            - propObjects[propVIDBase + 1].position.z - 0.68) < 0.001)
    for index, item in ipairs(preparing.poolPlan) do
        local vid = propVIDBase + index
        item.networkVID, item.status = index, "HELD"
        propRegistry[vid].serverVID = index
        propRegistry[vid].remoteVID = vid
        propRegistry[vid].vid = vid
    end
    nowMs = nowMs + 500
    runner.updateProps(preparing)
    nowMs = nowMs + 500
    expect("new pool confirms after its own control interval", runner.updateProps(preparing) == true)
    local ghostCalls, removedGhostTasks, ghostDelays = {}, {}, {}
    beamjoy_vehicles.setGhostReason = function(vid, reason, enabled)
        ghostCalls[#ghostCalls + 1] = { vid = vid, reason = reason, enabled = enabled }
    end
    async = {
        removeTask = function(name) removedGhostTasks[#removedGhostTasks + 1] = name end,
        delayTask = function(_, delay, name) ghostDelays[#ghostDelays + 1] = { delay = delay, name = name } end,
    }
    preparing.phase = "COUNTDOWN"
    expect("settled rock2 remains ready through COUNTDOWN", runner.updateProps(preparing) == true)
    preparing.phase, preparing.releaseInterval = "ACTIVE", 1
    runner.updateProps(preparing)
    local first = pendingReleaseAcks[1]
    first.object.veThawed = true
    expect("exact release applies one impulse", runner.onPropReleaseAck(first.vid, first.token,
        first.round, first.epoch, first.cycle) and #releaseImpulses == 1)
    expect("release ACK renews ghost without toggling it off",
        #ghostCalls == 1 and ghostCalls[1].vid == first.vid
            and ghostCalls[1].reason == "avalancheProp" and ghostCalls[1].enabled == true
            and ghostDelays[1].delay == 3000)
    first.object.position = vector(1000, 1000, 500)
    expect("duplicate release cannot repeat impulse", runner.onPropReleaseAck(first.vid, first.token,
        first.round, first.epoch, first.cycle) and #releaseImpulses == 1)
    expect("matching release token cannot bypass a stale round, epoch or cycle",
        not runner.onPropReleaseAck(first.vid, first.token, first.round - 1, first.epoch, first.cycle)
        and not runner.onPropReleaseAck(first.vid, first.token, first.round, first.epoch - 1, first.cycle)
        and not runner.onPropReleaseAck(first.vid, first.token, first.round, first.epoch, first.cycle - 1)
        and #releaseImpulses == 1)
    expect("released object retains owner and VID", propObjects[first.vid] == first.object
        and propRegistry[first.vid].ownerID == 7 and #propSpawnOptions == 4)
    expect("one prop enters reset", runner.requestPropCycleReset(preparing, first.vid))
    runner.updateProps(preparing)
    local reset = runnerRegressions.pendingCycleResetAcks[#runnerRegressions.pendingCycleResetAcks]
    expect("reset moves that object to its pad", reset and reset.object == first.object
        and #propSpawnOptions == 4 and #releaseImpulses == 1
        and math.abs(first.object.position.z - first.object.padSpawnTarget.z + 0.68) < 0.001)
    local resetMove = vehicleMoves[#vehicleMoves]
    local spawnDirection = propSpawnOptions[1].rot.direction
    expect("Bumps reset preserves refNode and initial spawn orientation",
        resetMove.vehicle == first.object and resetMove.options.preserveRefNode == true
        and resetMove.options.safe == false and resetMove.options.cling == false
        and math.abs(resetMove.direction.x + spawnDirection.x) < 0.001
        and math.abs(resetMove.direction.y + spawnDirection.y) < 0.001)
    expect("stale reset ACK cannot authorize cycle", not runner.onPropCycleResetAck(reset.vid,
        reset.token, reset.round, reset.epoch, reset.cycle - 1))
    expect("wrong reset token cannot authorize cycle", not runner.onPropCycleResetAck(reset.vid,
        reset.token + 1, reset.round, reset.epoch, reset.cycle))
    expect("wrong reset round and epoch cannot authorize cycle",
        not runner.onPropCycleResetAck(reset.vid, reset.token, reset.round + 1, reset.epoch, reset.cycle)
        and not runner.onPropCycleResetAck(reset.vid, reset.token, reset.round, reset.epoch + 1, reset.cycle))
    local resetRecord = findUpvalue(runner.updateProps, "current")
    local resetEntry = resetRecord.props[1]
    local pending, pendingStatus = runner.updateProps(preparing)
    expect("RESETTING pending retains stage VID and physical sample", not pending
        and pendingStatus.code == "prop_sync_pending"
        and pendingStatus.context.stage == "cycle_reset_ack_pending"
        and pendingStatus.context.vid == first.vid and pendingStatus.context.resetAck == false
        and pendingStatus.context.pos.z == first.object.position.z
        and pendingStatus.context.surfaceZ == resetEntry.padPoint.surfaceZ
        and pendingStatus.context.speed == 0)
    local movesBeforeRetry = #vehicleMoves
    nowMs = nowMs + 250
    runner.updateProps(preparing)
    local retriedReset = runnerRegressions.pendingCycleResetAcks[#runnerRegressions.pendingCycleResetAcks]
    expect("lost VE callback is retried after reset without another teleport", retriedReset ~= reset
        and retriedReset.vid == reset.vid and retriedReset.token == reset.token
        and retriedReset.object == reset.object and #propSpawnOptions == 4
        and #vehicleMoves == movesBeforeRetry)
    expect("exact reset ACK is accepted", runner.onPropCycleResetAck(reset.vid,
        reset.token, reset.round, reset.epoch, reset.cycle))
    expect("cycle reset ACK renews ghost without toggling it off",
        #ghostCalls == 2 and ghostCalls[2].vid == first.vid
            and ghostCalls[2].reason == "avalancheProp" and ghostCalls[2].enabled == true
            and ghostDelays[2].delay == 3000)
    expect("duplicate reset ACK does not move the prop or extend ghost protection again",
        runner.onPropCycleResetAck(reset.vid, reset.token, reset.round, reset.epoch, reset.cycle)
        and #ghostCalls == 2 and #vehicleMoves == movesBeforeRetry and #releaseImpulses == 1)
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
    expect("second release starts another reset of the same registered object",
        runner.requestPropCycleReset(preparing, first.vid))
    runner.updateProps(preparing)
    local secondReset = runnerRegressions.pendingCycleResetAcks[#runnerRegressions.pendingCycleResetAcks]
    expect("second reset returns origin to measured pad surface without Z drift",
        secondReset and secondReset.object == first.object and secondReset.cycle == 3
            and math.abs(first.object.position.z - first.object.padSpawnTarget.z + 0.68) < 0.001)
    expect("second exact reset ACK is accepted", runner.onPropCycleResetAck(secondReset.vid,
        secondReset.token, secondReset.round, secondReset.epoch, secondReset.cycle))
    runner.updateProps(preparing)
    nowMs = nowMs + 500
    runner.updateProps(preparing)
    local currentRecord = findUpvalue(runner.updateProps, "current")
    expect("second reset completes pad dwell into COOLDOWN",
        currentRecord and currentRecord.props[1].status == "COOLDOWN")
    propRegistry[first.vid].isLocal = false
    local owned, identityError = runner.updateProps(preparing)
    expect("lost local identity cancels the pool", owned == false and identityError
        and identityError.code == "prop_registry_not_local" and #releaseImpulses == 2)
    expect("cleanupProps removes Avalanche ghost tasks and reasons",
        #removedGhostTasks >= 4 and ghostCalls[#ghostCalls].reason == "avalancheProp"
            and ghostCalls[#ghostCalls].enabled == false)
    beamjoy_vehicles.setGhostReason, async = nil, nil
    propRegistry[first.vid].isLocal = true
    mode.onServerLeave()
end)()
;(function()
    propObjects, propRegistry, propSpawnOptions = {}, {}, {}
    beamjoy_vehicles.vehicles = propRegistry
    diagnosticSequence = diagnosticSequence + 1
    local preparing = lobby("pad-departed", diagnosticSequence, 0)
    preparing.phase, preparing.round, preparing.hostID, preparing.propOwnerID = "PREPARING", 1, 7, 7
    preparing.propPoolSize, preparing.participants = 4, countdown.participants
    preparing.poolSize, preparing.poolGeneration = 4, 1
    preparing.propCatalog, preparing.poolPlan = countdown.propCatalog, {}
    for index = 1, 4 do
        preparing.poolPlan[index] = { index = index, ownerID = 7, model = "rocks", config = "rock2",
            status = "PLANNED", generation = 1, sessionId = preparing.sessionId,
            round = 1, planEpoch = preparing.epoch }
    end
    callbacks.avalancheState(preparing)
    for index, item in ipairs(preparing.poolPlan) do
        local vid = propVIDBase + index
        item.networkVID, item.status = index, "HELD"
        propRegistry[vid].serverVID = index
        propRegistry[vid].remoteVID = vid
        propRegistry[vid].vid = vid
    end
    nowMs = nowMs + 500
    runner.updateProps(preparing)
    nowMs = nowMs + 500
    local ready = runner.updateProps(preparing)
    expect("settled pool confirms readiness on measured pad surface", ready == true)
    local object = propObjects[propVIDBase + 1]
    object.position = vector(object.position.x + 0.36, object.position.y, object.position.z)
    local stillReady, failure = runner.updateProps(preparing)
    expect("leaving pad after propsReady fails as prop_pad_departed",
        stillReady == false and failure and failure.code == "prop_pad_departed")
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
        preparing.poolSize, preparing.poolGeneration = 4, 1
        preparing.propCatalog, preparing.poolPlan = countdown.propCatalog, {}
        for index = 1, 4 do
            preparing.poolPlan[index] = { index = index, ownerID = 7, model = "rocks", config = "rock2",
                status = "PLANNED", generation = 1, sessionId = preparing.sessionId,
                round = 1, planEpoch = preparing.epoch }
        end
        callbacks.avalancheState(preparing)
        for index, item in ipairs(preparing.poolPlan) do
            local vid = propVIDBase + index
            item.networkVID, item.status = vid, "HELD"
            propRegistry[vid].serverVID = "7-" .. tostring(vid)
            propRegistry[vid].remoteVID = vid
            propRegistry[vid].vid = vid
        end
        nowMs = nowMs + 500
        runner.updateProps(preparing)
        nowMs = nowMs + 500
        assert(runner.updateProps(preparing) == true, "fixture requires a stable registered pad pool")
        local active = lobby(name, diagnosticSequence + 1, 0)
        active.phase, active.round, active.hostID, active.propOwnerID = "ACTIVE", 1, 7, 7
        active.propPoolSize, active.releaseInterval, active.participants = 4, 1, preparing.participants
        active.poolSize, active.poolGeneration = 4, 1
        active.propCatalog, active.poolPlan = preparing.propCatalog, preparing.poolPlan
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
    expect("numeric serverVID confirms a replica when owner and network ID match", runner.poolReplicasReady(replica))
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
        and #runnerRegressions.pendingCycleResetAcks >= resetsBeforeStall + 1
        and stalled.vid == first.vid and stalled.object == first.object
        and #propSpawnOptions == 4 and #releaseImpulses == 5)
    local resetRecord = findUpvalue(runner.updateProps, "current")
    local resetEntry
    for _, entry in ipairs(resetRecord.props) do
        if entry.vid == first.vid then resetEntry = entry; break end
    end
    nowMs = resetEntry.resetDeadlineAtMs
    expect("expired reset ACK is rejected", not runner.onPropCycleResetAck(stalled.vid,
        stalled.token, stalled.round, stalled.epoch, stalled.cycle))
    local timeoutOK, timeoutStatus = runner.updateProps(active)
    expect("reset timeout reports stage VID and finite pad telemetry", not timeoutOK
        and timeoutStatus.code == "prop_cycle_reset_timeout"
        and timeoutStatus.context.stage == "cycle_reset_ack_pending"
        and timeoutStatus.context.cycle == stalled.cycle and timeoutStatus.context.vid == first.vid
        and timeoutStatus.context.resetAck == false and timeoutStatus.context.pos
        and timeoutStatus.context.surfaceZ == resetEntry.padPoint.surfaceZ
        and timeoutStatus.context.z == resetEntry.padPoint.z
        and timeoutStatus.context.speed == 0 and timeoutStatus.context.delta == 0)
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

local function runReleaseRegressions()
    local function startReleaseTest(id, trackId)
        propFault = nil
        runner.stop()
        if mode.state and mode.state.active then
            callbacks.avalancheState({ active = false, sequence = (tonumber(mode.state.sequence) or 0) + 1 })
            mode.onUpdate()
        end
        mode.onServerLeave()
        propObjects, propRegistry, propSpawnOptions = {}, {}, {}
        pendingReleaseAcks, releaseImpulses = {}, {}
        runnerRegressions.pendingCycleResetAcks = {}
        beamjoy_vehicles.vehicles = propRegistry
        routeForwardX, routeForwardY = trackId == "Straight Up" and -math.sqrt(0.5) or 0,
            trackId == "Straight Up" and -math.sqrt(0.5) or 1
        spawnCallsThisBatch, surfaceQueryCalls = 0, 0
        diagnosticSequence = diagnosticSequence + 1
        local countdownState = lobby(id, diagnosticSequence, 0)
        countdownState.trackId = trackId
        countdownState.phase, countdownState.round, countdownState.hostID, countdownState.propOwnerID =
            "COUNTDOWN", 1, 7, 7
        countdownState.propPoolSize = 4
        countdownState.propProfiles = {
            Bumps = { releaseSpeed = 12, spawnProgress = { 0.78, 0.66, 0.54, 0.42 }, offsetAware = true },
            ["Straight Up"] = { releaseSpeed = 18, spawnProgress = { 0.78, 0.66, 0.54, 0.42 },
                offsetAware = true, heading = { x = 0.229, y = 0.973 } },
        }
        countdownState.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
        countdownState.poolSize, countdownState.poolGeneration = 4, 1
        countdownState.propCatalog, countdownState.poolPlan = countdown.propCatalog, {}
        for index = 1, 4 do
            countdownState.poolPlan[index] = { index = index, ownerID = 7, model = "rocks", config = "rock2",
                status = "PLANNED", generation = 1, sessionId = countdownState.sessionId,
                round = 1, planEpoch = countdownState.epoch }
        end
        callbacks.avalancheState(countdownState)
        for index, item in ipairs(countdownState.poolPlan) do
            local vid = propVIDBase + index
            item.networkVID, item.status = vid, "HELD"
            propRegistry[vid].serverVID = "7-" .. tostring(vid)
            propRegistry[vid].remoteVID = vid
            propRegistry[vid].vid = vid
        end
        nowMs = nowMs + 500
        runner.updateProps(countdownState)
        nowMs = nowMs + 500
        assert(runner.updateProps(countdownState) == true, "release test requires a stable pad pool")
        diagnosticSequence = diagnosticSequence + 1
        local activeState = lobby(id, diagnosticSequence, 0)
        activeState.trackId = trackId
        activeState.phase, activeState.round, activeState.hostID, activeState.propOwnerID = "ACTIVE", 1, 7, 7
        activeState.propPoolSize, activeState.participants = 4, countdownState.participants
        activeState.releaseInterval = 1
        activeState.propProfiles = countdownState.propProfiles
        activeState.poolSize, activeState.poolGeneration = 4, 1
        activeState.propCatalog, activeState.poolPlan = countdownState.propCatalog, countdownState.poolPlan
        local firstAck = #pendingReleaseAcks + 1
        callbacks.avalancheState(activeState)
        return activeState, firstAck, countdownState
    end

    local activeMissingState, _, countdownMissingState = startReleaseTest("active-missing-prop-no-topup", "Bumps")
    local activeMissingVID
    for vid in pairs(propObjects) do if vid ~= 55 then activeMissingVID = vid; break end end
    local activeSpawnCount = #propSpawnOptions
    if activeMissingVID then propObjects[activeMissingVID], propRegistry[activeMissingVID] = nil, nil end
    local countdownMissingOk, countdownMissingErr = runner.updateProps(countdownMissingState)
    expect("COUNTDOWN loss after first object fails closed without top-up",
        countdownMissingOk == false and countdownMissingErr and countdownMissingErr.code == "prop_object_missing"
            and #propSpawnOptions == activeSpawnCount)
    mode.onServerLeave()

    activeMissingState = startReleaseTest("active-missing-prop-no-topup-active", "Bumps")
    activeMissingVID = nil
    for vid in pairs(propObjects) do if vid ~= 55 then activeMissingVID = vid; break end end
    activeSpawnCount = #propSpawnOptions
    if activeMissingVID then propObjects[activeMissingVID], propRegistry[activeMissingVID] = nil, nil end
    local activeMissingOk = runner.updateProps(activeMissingState)
    expect("ACTIVE loss fails closed without spawning a late replacement",
        activeMissingVID ~= nil and activeMissingOk == false and #propSpawnOptions == activeSpawnCount)
    mode.onServerLeave()

    local function releasePoolWithIndividualAcks(activeState, firstAck)
        for i = firstAck, firstAck + 3 do
            while #pendingReleaseAcks < i do
                nowMs = nowMs + 1000
                runner.updateProps(activeState)
            end
            confirmReleaseAck(i)
        end
        runner.updateProps(activeState)
    end

    local rockActive, rockFirstAck = startReleaseTest("rock-release-speed", "Straight Up")
    local rockRecord = findUpvalue(runner.updateProps, "current")
    for _, entry in ipairs(rockRecord.props) do entry.releaseSpeed = 28 end
    rockActive.propProfiles["Straight Up"].releaseVelocity = { x = 4.096, y = 17.528, z = 0 }
    releasePoolWithIndividualAcks(rockActive, rockFirstAck)
    local rockImpulse = releaseImpulses[1]
    local directionLength = math.sqrt(4.096 ^ 2 + 17.528 ^ 2)
    expect("rock override normalizes Straight Up profile direction at 28 m/s",
        rockImpulse and math.abs(rockImpulse.vx - 28 * 4.096 / directionLength) < 0.001
            and math.abs(rockImpulse.vy - 28 * 17.528 / directionLength) < 0.001)
    local fallbackActive, fallbackFirstAck = startReleaseTest("rock-route-fallback", "Bumps")
    local fallbackRecord = findUpvalue(runner.updateProps, "current")
    for _, entry in ipairs(fallbackRecord.props) do entry.releaseSpeed = 26 end
    releasePoolWithIndividualAcks(fallbackActive, fallbackFirstAck)
    expect("rock override follows normalized reverse route without releaseVelocity",
        releaseImpulses[1] and math.abs(releaseImpulses[1].vy + 26) < 0.001)

    local straightActive, straightFirstAck = startReleaseTest("straight-release-profile", "Straight Up")
    straightActive.propProfiles["Straight Up"].releaseVelocity = { x = 4.096, y = 17.528, z = 0 }
    expect("Straight Up release remains pending until VE confirms move", #releaseImpulses == 0)
    releasePoolWithIndividualAcks(straightActive, straightFirstAck)
    expect("Straight Up profile points down its diagonal route at 18 m/s",
        #releaseImpulses == 4 and releaseImpulses[1].vx > 0 and releaseImpulses[1].vy > 0
            and math.abs(math.sqrt(releaseImpulses[1].vx ^ 2 + releaseImpulses[1].vy ^ 2
                + releaseImpulses[1].vz ^ 2) - 18) < 0.01)
    expect("entries without a speed override preserve exact profile velocity",
        releaseImpulses[1].vx == 4.096 and releaseImpulses[1].vy == 17.528
            and releaseImpulses[1].vz == 0)
    local straightObject = pendingReleaseAcks[straightFirstAck].object
    straightObject.position = vector(1000, 1000, 500)
    expect("Straight Up prop enters another cycle", runner.requestPropCycleReset(straightActive,
        straightObject:getID()))
    runner.updateProps(straightActive)
    local straightMove = vehicleMoves[#vehicleMoves]
    local straightDirection = propSpawnOptions[1].rot.direction
    expect("Straight Up reset uses configured heading and preserves refNode",
        straightMove.vehicle == straightObject and straightMove.options.preserveRefNode == true
        and math.abs(straightDirection.x - 0.229 / math.sqrt(0.229 ^ 2 + 0.973 ^ 2)) < 0.001
        and math.abs(straightMove.direction.x + straightDirection.x) < 0.001
        and math.abs(straightMove.direction.y + straightDirection.y) < 0.001)
    mode.onServerLeave()

    local unknownActive, unknownFirstAck = startReleaseTest("unknown-release-profile", "Unknown Track")
    releasePoolWithIndividualAcks(unknownActive, unknownFirstAck)
    expect("unknown tracks release normally without a release impulse",
        #releaseImpulses == 0 and runner.isPoolReleased(unknownActive))
    mode.onServerLeave()

    local remoteActive = startReleaseTest("remote-prop-copy", "Bumps")
    propFault = "registration_not_local"
    local remoteResult, remoteError = runner.updateProps(remoteActive)
    expect("a remote network copy is rejected before release impulse", not remoteResult
        and remoteError.code == "prop_registry_not_local" and #releaseImpulses == 0)
    mode.onServerLeave()

    local lostRegistrationActive, lostRegistrationFirstAck = startReleaseTest("release-registration-loss", "Bumps")
    propFault = "registration_pending"
    confirmReleaseAck(lostRegistrationFirstAck)
    local registrationResult, registrationError = runner.updateProps(lostRegistrationActive)
    expect("loss of complete network registration after release cancels before impulse",
        not registrationResult and registrationError.code == "prop_registration_lost"
            and #releaseImpulses == 0)
    propFault = nil
    local registrationCancel = lobby(lostRegistrationActive.sessionId, lostRegistrationActive.sequence + 1, 0)
    registrationCancel.phase, registrationCancel.round, registrationCancel.hostID, registrationCancel.propOwnerID =
        "ACTIVE", 1, 7, 7
    registrationCancel.propPoolSize, registrationCancel.participants = 4, lostRegistrationActive.participants
    registrationCancel.poolSize, registrationCancel.poolGeneration = 4, 1
    registrationCancel.propCatalog, registrationCancel.poolPlan =
        lostRegistrationActive.propCatalog, lostRegistrationActive.poolPlan
    callbacks.avalancheState(registrationCancel)
    expect("registration loss is reported through the existing round-cancel lifecycle",
        propReadyReports[#propReadyReports].ready == false
            and propReadyReports[#propReadyReports].diagnostic.code == "prop_registration_lost")
    registrationCancel.sequence = registrationCancel.sequence + 1
    callbacks.avalancheState(registrationCancel)
    expect("repeated ACTIVE after registration loss cannot add an impulse", #releaseImpulses == 0)
    mode.onServerLeave()

    for _, ambiguousResult in ipairs({ "impulse_false_after_effect", "impulse_exception_after_effect" }) do
        local ambiguousActive, ambiguousFirstAck = startReleaseTest("partial-" .. ambiguousResult, "Bumps")
        for i = ambiguousFirstAck, ambiguousFirstAck + 1 do
            while #pendingReleaseAcks < i do
                nowMs = nowMs + 1000
                runner.updateProps(ambiguousActive)
            end
            if i == ambiguousFirstAck + 1 then propFault = ambiguousResult end
            confirmReleaseAck(i)
        end
        local applied, failure = runner.updateProps(ambiguousActive)
        local attemptsAfterFailure = #releaseImpulses
        expect(ambiguousResult .. " after a second-prop side effect cancels the pool",
            not applied and failure.code ~= nil and attemptsAfterFailure == 2)
        propFault = nil
        local cancelSnapshot = lobby(ambiguousActive.sessionId, ambiguousActive.sequence + 1, 0)
        cancelSnapshot.phase, cancelSnapshot.round, cancelSnapshot.hostID, cancelSnapshot.propOwnerID =
            "ACTIVE", 1, 7, 7
        cancelSnapshot.propPoolSize, cancelSnapshot.participants = 4, ambiguousActive.participants
        cancelSnapshot.poolSize, cancelSnapshot.poolGeneration = 4, 1
        cancelSnapshot.propCatalog, cancelSnapshot.poolPlan = ambiguousActive.propCatalog, ambiguousActive.poolPlan
        callbacks.avalancheState(cancelSnapshot)
        expect("ambiguous result is reported through the existing round-cancel lifecycle",
            propReadyReports[#propReadyReports].ready == false
                and propReadyReports[#propReadyReports].diagnostic.code == failure.code)
        cancelSnapshot.sequence = cancelSnapshot.sequence + 1
        callbacks.avalancheState(cancelSnapshot)
        expect("repeated ACTIVE after partial release cannot repeat either impulse",
            #releaseImpulses == attemptsAfterFailure)
        mode.onServerLeave()
    end

    local timeoutActive = startReleaseTest("release-ack-timeout", "Bumps")
    nowMs = nowMs + 3001
    local timeoutResult, timeoutError = runner.updateProps(timeoutActive)
    expect("missing VE release confirmation cancels the round without an impulse",
        not timeoutResult and timeoutError.code == "prop_release_ack_timeout" and #releaseImpulses == 0)
    mode.onServerLeave()

    local lateAckActive, lateAckFirst = startReleaseTest("late-release-ack", "Bumps")
    nowMs = nowMs + 3001
    confirmReleaseAck(lateAckFirst)
    local lateAckResult, lateAckError = runner.updateProps(lateAckActive)
    expect("VE ACK delivered after deadline cancels before the next release update",
        not lateAckResult and lateAckError.code == "prop_release_ack_timeout" and #releaseImpulses == 0)
    mode.onServerLeave()

    local deadline2999Active, deadline2999First = startReleaseTest("release-ack-deadline-2999", "Bumps")
    nowMs = pendingReleaseAcks[deadline2999First].queuedAt + 2999
    expect("first VE ACK at 2999 ms is accepted", confirmReleaseAck(deadline2999First))
    releasePoolWithIndividualAcks(deadline2999Active, deadline2999First)
    local deadline2999Result = runner.updateProps(deadline2999Active)
    expect("all VE ACKs at 2999 ms allow release", deadline2999Result and #releaseImpulses == 4)
    mode.onServerLeave()

    local deadline3000Active, deadline3000First = startReleaseTest("release-ack-deadline-3000", "Bumps")
    nowMs = pendingReleaseAcks[deadline3000First].queuedAt + 3000
    expect("first VE ACK at 3000 ms is rejected", not confirmReleaseAck(deadline3000First))
    local deadline3000Result, deadline3000Error = runner.updateProps(deadline3000Active)
    expect("deadline rejection reports timeout and releases no impulse",
        not deadline3000Result and deadline3000Error.code == "prop_release_ack_timeout" and #releaseImpulses == 0)
    mode.onServerLeave()

    local replacedActive, replacedFirst = startReleaseTest("release-ack-object-replaced", "Bumps")
    local replacedAck = pendingReleaseAcks[replacedFirst]
    local originalProp = propObjects[replacedAck.vid]
    local replacementProp = { jbeam = "rocks", getVelocity = originalProp.getVelocity }
    propObjects[replacedAck.vid] = replacementProp
    expect("ACK for a substituted object is rejected", not confirmReleaseAck(replacedFirst))
    local replacedResult, replacedError = runner.updateProps(replacedActive)
    expect("object substitution cancels release without an impulse",
        not replacedResult and replacedError.code == "prop_object_replaced" and #releaseImpulses == 0)
    propObjects[replacedAck.vid] = originalProp
    mode.onServerLeave()

    local ownerExitActive = startReleaseTest("owner-exits-during-release", "Bumps")
    local ownerExitState = lobby(ownerExitActive.sessionId, ownerExitActive.sequence + 1, 0)
    ownerExitState.phase, ownerExitState.round = "LOBBY", 1
    ownerExitState.hostID, ownerExitState.propOwnerID = 8, 8
    ownerExitState.propPoolSize, ownerExitState.participants = 4, ownerExitActive.participants
    callbacks.avalancheState(ownerExitState)
    expect("owner departure during pending VE release cancels without an impulse",
        #releaseImpulses == 0)
    mode.onServerLeave()
    runner.stop()
    routeForwardX, routeForwardY = 0, 1
end
runReleaseRegressions()

;(function()
    mode.onServerLeave()
    propObjects, propRegistry, propSpawnOptions = {}, {}, {}
    beamjoy_vehicles.vehicles = propRegistry
    denyPropSpawn, propFault = true, nil
    diagnosticSequence = diagnosticSequence + 1
    local capCountdown = lobby("vehicle-cap", diagnosticSequence, 0)
    capCountdown.phase, capCountdown.round, capCountdown.hostID, capCountdown.propOwnerID = "COUNTDOWN", 1, 7, 7
    capCountdown.propPoolSize = 4
    capCountdown.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
    testPoolPlan(capCountdown)
    local fallbacksBeforeCap = fallbackSpawnCalls
    callbacks.avalancheState(capCountdown)
    expect("native nil after authorized system request retries the selector base spawner",
        fallbackSpawnCalls == fallbacksBeforeCap + 1)
    local failedPropsAck = propReadyReports[#propReadyReports]
    expect("spawn rejection reports its specific ACK code and context",
        failedPropsAck and failedPropsAck.ready == false and failedPropsAck.diagnostic
            and failedPropsAck.diagnostic.code == "prop_spawn_rejected"
            and failedPropsAck.diagnostic.context.index == 1
            and failedPropsAck.diagnostic.context.model == "rocks"
            and mode.state.runtimeErrorCode == "prop_spawn_rejected")
    mode.onServerLeave()

    propFault, denyPropSpawn, spawnCallsThisBatch = "other_hook_denies", false, 0
    diagnosticSequence = diagnosticSequence + 1
    local deniedState = lobby("other-hook-denies-system-prop", diagnosticSequence, 0)
    deniedState.phase, deniedState.round, deniedState.hostID, deniedState.propOwnerID = "COUNTDOWN", 1, 7, 7
    deniedState.propPoolSize = 4
    deniedState.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
    testPoolPlan(deniedState)
    local previousFallbacks, previousProps = fallbackSpawnCalls, #propSpawnOptions
    callbacks.avalancheState(deniedState)
    expect("explicit second-hook denial is not bypassed by selector fallback",
        fallbackSpawnCalls == previousFallbacks and #propSpawnOptions == previousProps
            and mode.state.runtimeErrorCode == "prop_spawn_rejected")
    propFault = nil
    mode.onServerLeave()

    propFault, denyPropSpawn, spawnCallsThisBatch = "deny_base_after_spawn", false, 0
    holdPropDeletion = true
    diagnosticSequence = diagnosticSequence + 1
    local deniedBaseState = lobby("base-hook-denies-after-object", diagnosticSequence, 0)
    deniedBaseState.phase, deniedBaseState.round, deniedBaseState.hostID, deniedBaseState.propOwnerID =
        "COUNTDOWN", 1, 7, 7
    deniedBaseState.propPoolSize = 4
    deniedBaseState.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
    testPoolPlan(deniedBaseState)
    local previousBaseFallbacks = fallbackSpawnCalls
    callbacks.avalancheState(deniedBaseState)
    expect("object returned after fallback hook veto is deleted and rejected",
        fallbackSpawnCalls == previousBaseFallbacks + 1
            and next(propObjects) ~= nil and mode.state.runtimeErrorCode == "prop_spawn_rejected")
    local deniedCleanup = lobby(deniedBaseState.sessionId, diagnosticSequence + 1, 0)
    diagnosticSequence = diagnosticSequence + 1
    deniedCleanup.round, deniedCleanup.cleanupSessionId, deniedCleanup.cleanupRound, deniedCleanup.cleanupTicket =
        1, deniedBaseState.sessionId, 1, 9011
    local deniedCleanupAcks = #cleanupAcks
    callbacks.avalancheState(deniedCleanup)
    expect("cleanup ACK waits while delete returns success but object remains",
        next(propObjects) ~= nil and #cleanupAcks == deniedCleanupAcks)
    holdPropDeletion = false
    nowMs = nowMs + 501
    mode.onUpdate()
    expect("cleanup ACK follows verified removal after a delayed delete",
        next(propObjects) == nil and #cleanupAcks == deniedCleanupAcks + 1)
    propFault = nil
    mode.onServerLeave()

    propFault, denyPropSpawn, spawnCallsThisBatch = "selector_global_cap", false, 0
    diagnosticSequence = diagnosticSequence + 1
    local globalCapState = lobby("prop-global-cap", diagnosticSequence, 0)
    globalCapState.phase, globalCapState.round, globalCapState.hostID, globalCapState.propOwnerID =
        "COUNTDOWN", 1, 7, 7
    globalCapState.propPoolSize = 4
    globalCapState.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
    testPoolPlan(globalCapState)
    local previousFallbackCount, previousPropCount = fallbackSpawnCalls, #propSpawnOptions
    callbacks.avalancheState(globalCapState)
    expect("captured wrapper still enforces BeamMP global vehicle cap",
        fallbackSpawnCalls == previousFallbackCount + 1 and #propSpawnOptions == previousPropCount
            and mode.state.runtimeErrorCode == "prop_spawn_rejected")
    propFault = nil
    mode.onServerLeave()
end)()

;(function()
    local function propDiagnosticCase(fault, expectedCode, expectedContext, poolSize, waitMs)
        mode.onServerLeave()
        propObjects, propRegistry, propSpawnOptions = {}, {}, {}
        beamjoy_vehicles.vehicles = propRegistry
        propFault, playerVehicleReads, vec3Calls, surfaceQueryCalls = fault, 0, 0, 0
        spawnCallsThisBatch = 0
        propDeleteFailures = (fault == "vid_unavailable" or fault == "vid_invalid") and 1 or 0
        denyPropSpawn = false
        diagnosticSequence = diagnosticSequence + 1
        local id = "prop-diagnostic-" .. fault
        local state = lobby(id, diagnosticSequence, 0)
        state.phase, state.round, state.hostID, state.propOwnerID, state.propPoolSize =
            "COUNTDOWN", 1, 7, 7, poolSize or 4
        state.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
        testPoolPlan(state)
        if waitMs then
            state.poolSize, state.poolGeneration = state.propPoolSize, 1
            state.propCatalog = { { model = "rocks", config = "rock2", enabled = true } }
            state.poolPlan = {}
            for index = 1, state.poolSize do
                state.poolPlan[index] = {
                    index = index, ownerID = 7, model = "rocks", config = "rock2",
                    status = "PLANNED", generation = 1, sessionId = id, round = 1, planEpoch = state.epoch,
                }
            end
        end
        local before = #propReadyReports
        callbacks.avalancheState(state)
        if fault == "position_query_failed" or fault == "position_invalid" then
            for index, item in ipairs(state.poolPlan) do
                local vid = propVIDBase + index
                item.networkVID, item.status = vid, "HELD"
                propRegistry[vid].serverVID = "7-" .. tostring(vid)
                propRegistry[vid].remoteVID = vid
                propRegistry[vid].vid = vid
            end
            state.sequence = state.sequence + 1
            callbacks.avalancheState(state)
        end
        if waitMs then
            nowMs = nowMs + waitMs
            mode.onUpdate()
        end
        local report = propReadyReports[#propReadyReports]
        expect(fault .. " returns its specific terminal diagnostic",
            #propReadyReports >= before + 1 and report.ready == false and report.diagnostic
                and report.diagnostic.code == expectedCode and mode.state.runtimeErrorCode == expectedCode)
        expect(fault .. " writes the diagnostic to the client log",
            clientLogs[#clientLogs] and clientLogs[#clientLogs].message:find("code=" .. expectedCode, 1, true))
        if expectedContext then
            expect(fault .. " includes the locating context",
                report.diagnostic.context and report.diagnostic.context[expectedContext] ~= nil)
        end
        if fault == "vid_unavailable" or fault == "vid_invalid" then
            local cleanupState = lobby(id, diagnosticSequence + 1, 0)
            diagnosticSequence = diagnosticSequence + 1
            cleanupState.round, cleanupState.cleanupSessionId, cleanupState.cleanupRound, cleanupState.cleanupTicket =
                1, id, 1, 9003
            local cleanupBefore = #cleanupAcks
            callbacks.avalancheState(cleanupState)
            expect(fault .. " failed delete retains the object for another cleanup pass",
                next(propObjects) ~= nil and #cleanupAcks == cleanupBefore)
            propFault = nil
            nowMs = nowMs + 501
            mode.onUpdate()
            expect(fault .. " retries deletion without a usable VID before cleanup ACK",
                next(propObjects) == nil and #cleanupAcks == cleanupBefore + 1)
        end
        if fault == "registration_not_local" then
            local cleanupState = lobby(id, diagnosticSequence + 1, 0)
            diagnosticSequence = diagnosticSequence + 1
            cleanupState.round, cleanupState.cleanupSessionId, cleanupState.cleanupRound, cleanupState.cleanupTicket =
                1, id, 1, 9002
            local cleanupBefore = #cleanupAcks
            callbacks.avalancheState(cleanupState)
            nowMs = nowMs + 5001
            mode.onUpdate()
            expect("registration failure deletes the exact partial pool before cleanup ACK",
                next(propObjects) == nil and #cleanupAcks == cleanupBefore + 1)
        end
        if fault == "model_changed" then
            for _, object in pairs(propObjects) do object.jbeam = "rocks" end
        end
        propFault = nil
        mode.onServerLeave()
        expect(fault .. " teardown leaves no spawned prop object behind", next(propObjects) == nil)
    end

    propDiagnosticCase("pool-size-invalid", "prop_pool_plan_invalid", "reason", 17)
    segmentRise = 0
    propDiagnosticCase("no-uphill-segment", "prop_incline_no_uphill_segment", "reason")
    segmentRise = 30
    segmentWidth = 4
    propDiagnosticCase("incline-too-narrow", "prop_incline_too_narrow", "reason")
    segmentWidth = 20
    propDiagnosticCase("incline_surface_query_failed", "prop_surface_query_failed", "index")
    propDiagnosticCase("incline_surface_height_invalid", "prop_surface_height_invalid", "valueType")
    propDiagnosticCase("surface_query_failed", "pad_surface_query_failed", "reason", 4, 1500)
    propDiagnosticCase("surface_height_invalid", "pad_candidate_unavailable", "reason", 4, 1500)
    propDiagnosticCase("transform_failed", "prop_transform_failed", "index")
    propDiagnosticCase("spawn_exception", "prop_spawn_exception", "error")
    propDiagnosticCase("spawn_rejected", "prop_spawn_rejected", "model")
    propDiagnosticCase("vid_unavailable", "prop_vid_unavailable", "index")
    propDiagnosticCase("vid_invalid", "prop_vid_invalid", "valueType")
    propDiagnosticCase("player_vehicle_query_failed", "prop_player_vehicle_query_failed")
    propDiagnosticCase("player_vehicle_missing", "prop_player_vehicle_missing")
    propDiagnosticCase("player_vehicle_is_prop", "prop_player_vehicle_is_prop")
    propDiagnosticCase("player_vehicle_changed", "prop_player_vehicle_changed")
    propDiagnosticCase("registry_lookup_failed", "prop_registry_lookup_failed", "vid")
    propDiagnosticCase("registration_not_local", "prop_registry_not_local", "vid")
    propDiagnosticCase("registration_wrong_type", "prop_registry_wrong_type", "vid")
    propDiagnosticCase("registration_locality_invalid", "prop_registration_locality_invalid", "vid")
    propDiagnosticCase("registration_type_invalid", "prop_registration_type_invalid", "vid")
    propDiagnosticCase("registration_object_mismatch", "prop_registration_object_mismatch", "vid")
    propDiagnosticCase("object_lookup_failed", "prop_object_lookup_failed", "vid")
    propDiagnosticCase("object_replaced", "prop_object_replaced", "vid")
    propDiagnosticCase("model_changed", "prop_model_changed", "vid")
    propDiagnosticCase("position_query_failed", "prop_position_query_failed", "vid")
    propDiagnosticCase("position_invalid", "prop_position_invalid", "vid")

    propFault, playerVehicleReads, vec3Calls, spawnCallsThisBatch = "spawn_rejected_after_one", 0, 0, 0
    diagnosticSequence = diagnosticSequence + 1
    local partialProps = lobby("partial-prop-pool", diagnosticSequence, 0)
    partialProps.phase, partialProps.round, partialProps.hostID, partialProps.propOwnerID, partialProps.propPoolSize =
        "COUNTDOWN", 1, 7, 7, 4
    partialProps.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
    testPoolPlan(partialProps)
    callbacks.avalancheState(partialProps)
    expect("partial pool failure identifies the failing spawn and retains the created object for teardown",
        propReadyReports[#propReadyReports].diagnostic.code == "prop_spawn_rejected"
            and propReadyReports[#propReadyReports].diagnostic.context.index == 2 and next(propObjects) ~= nil)
    propFault = nil
    local partialLobby = lobby(partialProps.sessionId, diagnosticSequence + 1, 0)
    diagnosticSequence = diagnosticSequence + 1
    partialLobby.round, partialLobby.cleanupSessionId, partialLobby.cleanupRound, partialLobby.cleanupTicket =
        1, partialProps.sessionId, 1, 9001
    local cleanupCountBeforePartialFailure = #cleanupAcks
    callbacks.avalancheState(partialLobby)
    expect("partial pool cleanup deletes spawned props before cleanup ACK",
        next(propObjects) == nil and #cleanupAcks == cleanupCountBeforePartialFailure + 1)
    mode.onServerLeave()

    local function pendingPropCase(fault, id, label)
        propObjects, propRegistry, propSpawnOptions = {}, {}, {}
        beamjoy_vehicles.vehicles = propRegistry
        propFault = fault
        diagnosticSequence = diagnosticSequence + 1
        local state = lobby(id, diagnosticSequence, 0)
        state.phase, state.round, state.hostID, state.propOwnerID, state.propPoolSize = "COUNTDOWN", 1, 7, 7, 4
        state.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
        testPoolPlan(state)
        local before = #propReadyReports
        callbacks.avalancheState(state)
        expect(label .. " does not emit an early ready or failure ACK",
            #propReadyReports == before + 1 and propReadyReports[#propReadyReports].ready == "pending"
                and propReadyReports[#propReadyReports].diagnostic.code == "prop_sync_pending"
                and mode.state.runtimeErrorCode == nil)
        expect(label .. " is written as an informational pending event",
            clientLogs[#clientLogs] and clientLogs[#clientLogs].level == "I"
                and clientLogs[#clientLogs].message:find("prop preparation pending", 1, true))
        propFault = nil
        for index, item in ipairs(state.poolPlan) do
            local vid = propVIDBase + index
            item.networkVID, item.status = vid, "HELD"
            propRegistry[vid].serverVID = "7-" .. tostring(vid)
            propRegistry[vid].remoteVID = vid
            propRegistry[vid].vid = vid
        end
        mode.onUpdate()
        nowMs = nowMs + 500
        mode.onUpdate()
        local noFailureReport = true
        for reportIndex = before + 1, #propReadyReports do
            if propReadyReports[reportIndex].ready == false then noFailureReport = false end
        end
        expect(label .. " resolves without a false failure ACK",
            noFailureReport and propReadyReports[#propReadyReports].ready == true)
        mode.onServerLeave()
    end
    pendingPropCase("registration_pending", "prop-registration-pending", "registration pending")
    pendingPropCase("velocity_unavailable", "prop-velocity-pending", "velocity confirmation pending")

    for _, releaseFailure in ipairs({
        { "release_transform_failed", "prop_transform_failed" },
        { "release_ack_command_failed", "prop_transform_ack_command_failed" },
    }) do
        propObjects, propRegistry, propSpawnOptions = {}, {}, {}
        beamjoy_vehicles.vehicles = propRegistry
        propFault = nil
        diagnosticSequence = diagnosticSequence + 1
        local releaseProps = lobby("prop-" .. releaseFailure[1], diagnosticSequence, 0)
        releaseProps.phase, releaseProps.round, releaseProps.hostID, releaseProps.propOwnerID =
            "COUNTDOWN", 1, 7, 7
        releaseProps.propPoolSize = 4
        releaseProps.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
        testPoolPlan(releaseProps)
        local pendingReports = #propReadyReports
        callbacks.avalancheState(releaseProps)
        registerTestPool(releaseProps)
        nowMs = nowMs + 500
        mode.onUpdate()
        nowMs = nowMs + 500
        mode.onUpdate()
        expect(releaseFailure[1] .. " countdown success ACK is sent before active release",
            #propReadyReports >= pendingReports + 2 and propReadyReports[#propReadyReports].ready == true)
        propFault = releaseFailure[1]
        local activeReleaseFail = lobby(releaseProps.sessionId, diagnosticSequence + 1, 0)
        diagnosticSequence = diagnosticSequence + 1
        activeReleaseFail.phase, activeReleaseFail.round, activeReleaseFail.hostID, activeReleaseFail.propOwnerID =
            "ACTIVE", 1, 7, 7
        activeReleaseFail.propPoolSize = 4
        activeReleaseFail.participants = releaseProps.participants
        activeReleaseFail.poolSize, activeReleaseFail.poolGeneration = 4, 1
        activeReleaseFail.propCatalog, activeReleaseFail.poolPlan = releaseProps.propCatalog, releaseProps.poolPlan
        callbacks.avalancheState(activeReleaseFail)
        local releaseReport = propReadyReports[#propReadyReports]
        expect(releaseFailure[1] .. " has a distinct diagnostic",
            releaseReport.ready == false and releaseReport.diagnostic.code == releaseFailure[2])
        propFault = nil
        mode.onServerLeave()
    end

    local function activePropDiagnosticCase(fault, expectedCode)
        propObjects, propRegistry, propSpawnOptions = {}, {}, {}
        pendingReleaseAcks, releaseImpulses = {}, {}
        beamjoy_vehicles.vehicles = propRegistry
        propFault = nil
        diagnosticSequence = diagnosticSequence + 1
        local id = "active-prop-diagnostic-" .. fault
        local countdownState = lobby(id, diagnosticSequence, 0)
        countdownState.phase, countdownState.round, countdownState.hostID, countdownState.propOwnerID =
            "COUNTDOWN", 1, 7, 7
        countdownState.propPoolSize = 4
        countdownState.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
        testPoolPlan(countdownState)
        local before = #propReadyReports
        callbacks.avalancheState(countdownState)
        registerTestPool(countdownState)
        nowMs = nowMs + 500
        mode.onUpdate()
        nowMs = nowMs + 500
        mode.onUpdate()
        local activeState = lobby(id, diagnosticSequence + 1, 0)
        diagnosticSequence = diagnosticSequence + 1
        activeState.phase, activeState.round, activeState.hostID, activeState.propOwnerID = "ACTIVE", 1, 7, 7
        activeState.propPoolSize, activeState.participants = 4, countdownState.participants
        activeState.releaseInterval = 1
        activeState.poolSize, activeState.poolGeneration = 4, 1
        activeState.propCatalog, activeState.poolPlan = countdownState.propCatalog, countdownState.poolPlan
        local firstPendingAck = #pendingReleaseAcks + 1
        callbacks.avalancheState(activeState)
        for i = firstPendingAck, firstPendingAck + 3 do
            while #pendingReleaseAcks < i do
                nowMs = nowMs + 1000
                runner.updateProps(activeState)
            end
            confirmReleaseAck(i)
        end
        runner.updateProps(activeState)
        propFault = fault
        nowMs = nowMs + 501
        mode.onUpdate()
        local report = propReadyReports[#propReadyReports]
        expect(fault .. " active-pool health failure has a specific diagnostic",
            #propReadyReports >= before + 4 and report.ready == false
                and report.diagnostic.code == expectedCode and mode.state.runtimeErrorCode == expectedCode)
        propFault = nil
        mode.onServerLeave()
    end
    activePropDiagnosticCase("position_query_failed", "prop_position_query_failed")
    activePropDiagnosticCase("position_unavailable", "prop_position_unavailable")
    activePropDiagnosticCase("position_invalid", "prop_position_invalid")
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
runnerRegressions.savedPoolReplicasReady = runner.poolReplicasReady
runner.placeForRound = function() return true end
runner.isTrackReady = function() return true end
runner.poolReplicasReady = function() return true end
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
runner.placeForRound, runner.isTrackReady, runner.poolReplicasReady =
    placeForRound, isTrackReady, runnerRegressions.savedPoolReplicasReady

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
    testPoolPlan(delayed)
    surfaceReadyAtMs = nowMs + 400
    propFault = "surface_delayed_success"
    callbacks.avalancheState(delayed)
    local waiting, waitResult = runner.updateProps(mode.state)
    expect("delayed surface stays pending before bounded retry", waiting == false
        and waitResult.code == "prop_sync_pending" and #propSpawnOptions == 0)
    nowMs = nowMs + 400
    runner.updateProps(mode.state)
    registerTestPool(delayed)
    nowMs = nowMs + 500
    runner.updateProps(delayed)
    nowMs = nowMs + 500
    expect("surface recovery creates and settles the same four props", runner.updateProps(delayed) == true
        and #propSpawnOptions == 4)
    mode.onServerLeave()
    propFault = nil

    diagnosticSequence = diagnosticSequence + 1
    local mismatch = lobby("surface-mismatch-executed", diagnosticSequence, 0)
    mismatch.phase, mismatch.round, mismatch.hostID, mismatch.propOwnerID = "PREPARING", 1, 7, 7
    mismatch.propPoolSize, mismatch.participants = 4, delayed.participants
    testPoolPlan(mismatch)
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
local emptyLobby = poolPlanSnapshot(4)
emptyLobby.poolPlan = {}
expect("empty LOBBY poolPlan with retained poolSize is valid",
    runner.updateProps(emptyLobby) == true)
expect("missing poolPlan cannot report replicas ready", runner.poolReplicasReady({}) == false)
for _, phase in ipairs({ "PREPARING", "COUNTDOWN", "ACTIVE" }) do
    local emptyActive = poolPlanSnapshot(4)
    emptyActive.phase, emptyActive.round, emptyActive.poolPlan = phase, 1, {}
    local ok, failure = runner.updateProps(emptyActive)
    expect("empty " .. phase .. " poolPlan fails closed", not ok and failure
        and failure.code == "prop_pool_plan_invalid" and failure.context.reason == "declared_size_mismatch")
    local missingActive = poolPlanSnapshot(4)
    missingActive.phase, missingActive.round, missingActive.poolPlan = phase, 1, nil
    local missingOk, missingFailure = runner.updateProps(missingActive)
    expect("missing " .. phase .. " poolPlan fails closed without rock2 fallback",
        not missingOk and missingFailure and missingFailure.code == "prop_pool_plan_invalid"
            and missingFailure.context.reason == "pool_plan_missing")
end
local expandedMax = poolPlanSnapshot(13)
expandedMax.poolSizeMax = 16
expect("server poolSizeMax permits a larger valid plan", runner.updateProps(expandedMax) == true)
for _, invalidMax in ipairs({ 0, -1, 4.5, 0 / 0, math.huge, -math.huge }) do
    local invalidLimit = poolPlanSnapshot(4)
    invalidLimit.poolSizeMax = invalidMax
    local valid, failure = runner.updateProps(invalidLimit)
    expect("invalid explicit poolSizeMax fails closed: " .. tostring(invalidMax),
        valid == false and failure and failure.code == "prop_pool_plan_invalid")
end
local limitedMax = poolPlanSnapshot(5)
limitedMax.phase, limitedMax.poolSizeMax = "PREPARING", 4
local limitedOk, limitedError = runner.updateProps(limitedMax)
expect("server poolSizeMax rejects a plan above its limit",
    not limitedOk and limitedError and limitedError.context.reason == "declared_size_invalid")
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
for _, code in ipairs({
    "prop_transform_ack_command_failed",
    "prop_transform_invalid",
    "prop_pad_missing",
    "prop_pad_index_invalid",
    "prop_cycle_reset_ack_identity_invalid",
    "prop_pool_generation_changed",
    "prop_registration_owner_mismatch",
    "prop_registration_identity_mismatch",
    "prop_pool_entry_mismatch",
}) do
    local key = '"beamjoy.window.main.tabs.avalanche.errors.' .. code .. '"'
    expect(code .. " has en-US and ru_RU translations",
        enLocaleText:find(key, 1, true) ~= nil and ruLocaleText:find(key, 1, true) ~= nil)
end
mode.onServerLeave()

end)()

;(function()
    local function startModern(label)
        mode.onServerLeave()
        propObjects, propRegistry, propSpawnOptions = {}, {}, {}
        beamjoy_vehicles.vehicles = propRegistry
        propVIDBase, deferPropRegistry = 75882, true
        diagnosticSequence = diagnosticSequence + 1
        local state = lobby(label, diagnosticSequence, 0)
        state.phase, state.round, state.hostID, state.propOwnerID = "PREPARING", 1, 7, 7
        state.poolSize, state.propPoolSize, state.poolGeneration = 4, 4, 1
        state.participants = { { playerID = 7, playerName = "local player", status = "RACING" } }
        state.propCatalog = { { model = "rocks", config = "rock2", enabled = true } }
        state.poolPlan = {}
        for i = 1, 4 do
            state.poolPlan[i] = { index = i, ownerID = 7, model = "rocks", config = "rock2",
                status = "PLANNED", generation = 1, sessionId = label, round = 1, planEpoch = state.epoch }
        end
        callbacks.avalancheState(state)
        local ok, reason = runner.updateProps(state)
        expect("modern pool waits after local spawn without network registration", not ok
            and reason.code == "prop_sync_pending" and #propSpawnOptions == 4)
        return state
    end
    local function register(i, serverVID)
        local vid = propVIDBase + i
        propRegistry[vid] = { isLocal = true, type = "prop", veh = propObjects[vid],
            vid = vid, ownerID = 7, remoteVID = vid, serverVID = serverVID or i }
        return vid
    end
    local function bind(state, i)
        state.poolGeneration = state.poolGeneration + 1
        state.poolPlan[i].networkVID, state.poolPlan[i].status = i, "HELD"
        return runner.updateProps(state)
    end
    local state = startModern("network-order")
    local firstVID = register(1, 1)
    local ok, reason = runner.updateProps(state)
    expect("registry before slot networkVID remains pending", not ok and reason.code == "prop_sync_pending")
    ok, reason = bind(state, 1)
    expect("poolGeneration 1 to 2 does not invalidate first registered prop",
        not ok and reason.code == "prop_sync_pending")
    ok, reason = bind(state, 2)
    expect("slot networkVID before registry remains pending", not ok and reason.code == "prop_sync_pending")
    register(2, 2)
    register(3, "7-3")
    bind(state, 3)
    register(4, 4)
    bind(state, 4)
    nowMs = nowMs + 500
    runner.updateProps(state)
    nowMs = nowMs + 500
    expect("numeric and owner-prefixed server keys settle after poolGeneration reaches five",
        runner.updateProps(state) == true and state.poolGeneration == 5
            and runner.poolReplicasReady(state))
    local registeredProp = beamjoy_avalanchePropPool.registeredProp
    local ownedPool = findUpvalue(runner.updateProps, "current")
    assert(type(registeredProp) == "function" and ownedPool and ownedPool.props[1])
    local legacyEntry = ownedPool.props[1]
    local savedSession, savedNetworkVID = legacyEntry.planSessionId, legacyEntry.networkVID
    legacyEntry.planSessionId, legacyEntry.networkVID = nil, nil
    expect("legacy entry without planSessionId accepts valid numeric server key",
        registeredProp(ownedPool, legacyEntry) ~= nil)
    legacyEntry.planSessionId, legacyEntry.networkVID = savedSession, savedNetworkVID
    local first = propRegistry[firstVID]
    first.serverVID = first.remoteVID
    expect("serverVID equal to remote GE VID cannot confirm a different network VID",
        not runner.poolReplicasReady(state))
    first.serverVID = 1
    first.ownerID = 8
    expect("foreign registry owner cannot confirm a replica", not runner.poolReplicasReady(state))
    first.ownerID = 7
    first.serverVID = "7-1junk"
    expect("nonnumeric server key suffix cannot confirm a replica", not runner.poolReplicasReady(state))
    first.serverVID = 1
    legacyEntry.registered = false
    for _, case in ipairs({
        { "foreign owner", function() first.ownerID = 8 end,
            "prop_registration_owner_mismatch" },
        { "remote GE ID used as server ID", function() first.serverVID = first.remoteVID end,
            "prop_registration_identity_mismatch" },
        { "nonnumeric server key suffix", function() first.serverVID = "7-1junk" end,
            "prop_registration_identity_mismatch" },
        { "invalid remote VID", function() first.remoteVID = "bad" end,
            "prop_registration_identity_mismatch" },
        { "different local registry VID", function() first.vid = firstVID + 1 end,
            "prop_registration_identity_mismatch" },
    }) do
        case[2]()
        local object, _, failure = registeredProp(ownedPool, legacyEntry)
        expect(case[1] .. " fails before registration", object == nil and failure == case[3])
        first.ownerID, first.serverVID, first.remoteVID, first.vid = 7, 1, firstVID, firstVID
    end
    legacyEntry.registered = true
    local reconcileOwnedPool = findUpvalue(beamjoy_avalanchePropPool.prepare, "reconcileOwnedPool")
    assert(type(reconcileOwnedPool) == "function")
    for _, case in ipairs({
        { "network VID change", function(s) s.poolPlan[1].networkVID = 99 end },
        { "slot generation change", function(s) s.poolPlan[1].generation = 2 end },
    }) do
        local savedNetwork, savedGeneration = state.poolPlan[1].networkVID, state.poolPlan[1].generation
        case[2](state)
        local valid, failure = reconcileOwnedPool(ownedPool, state.poolPlan, 7, false)
        expect(case[1] .. " fails after registration", not valid and failure == "prop_pool_entry_mismatch")
        state.poolPlan[1].networkVID, state.poolPlan[1].generation = savedNetwork, savedGeneration
    end
    mode.onServerLeave()
    propVIDBase, deferPropRegistry = 100, false
end)()

;(function()
    local function resetPadHarness()
        mode.onServerLeave()
        runner.stop()
        propObjects, propRegistry, propSpawnOptions = {}, {}, {}
        pendingReleaseAcks, releaseImpulses = {}, {}
        runnerRegressions.pendingCycleResetAcks = {}
        beamjoy_vehicles.vehicles = propRegistry
        propFault, denyPropSpawn, holdPropDeletion = nil, false, false
        padMock.fault, padMock.customTriggers, padMock.realisticTerrain = nil, nil, false
        padMock.denseCount, padMock.denseStep = nil, 1.32
        padMock.startX, padMock.startY, padMock.startZ = 200, 0, 250
        padMock.activeMeshes, padMock.collidableMeshes, padMock.missionGroup = {}, {}, {}
        padMock.createCalls, padMock.meshCreateCalls, padMock.deleteCalls, padMock.reloadCalls = 0, 0, 0, 0
        routeForwardX, routeForwardY, segmentWidth, segmentRise = 0, 1, 20, 0
    end

    local function verifyMeshWinding(mesh)
        local sub = mesh and mesh.lods and mesh.lods[1] and mesh.lods[1][1]
        if not sub or #sub.verts ~= 24 or #sub.faces ~= 36 then return false end
        local seenTop, seenBottom = false, false
        for _, v in ipairs(sub.verts) do
            if math.abs(v.z) < 1e-6 then seenTop = true end
            if math.abs(v.z + 1) < 1e-6 then seenBottom = true end
        end
        if not seenTop or not seenBottom then return false end
        for i = 1, #sub.faces, 3 do
            local a = sub.verts[sub.faces[i].v + 1]
            local b = sub.verts[sub.faces[i + 1].v + 1]
            local c = sub.verts[sub.faces[i + 2].v + 1]
            local n = sub.normals[sub.faces[i].n + 1]
            local abx, aby, abz = b.x - a.x, b.y - a.y, b.z - a.z
            local acx, acy, acz = c.x - a.x, c.y - a.y, c.z - a.z
            local cx = aby * acz - abz * acy
            local cy = abz * acx - abx * acz
            local cz = abx * acy - aby * acx
            if cx * n.x + cy * n.y + cz * n.z >= 0 then return false end
        end
        return true
    end

    local function buildPlanState(sessionId, trackId, offsetX, phase, round, poolSize, seq)
        local s = lobby(sessionId, seq, offsetX)
        s.trackId, s.phase, s.round, s.hostID, s.propOwnerID = trackId, phase, round, 7, 7
        s.poolSize, s.propPoolSize, s.poolGeneration = poolSize, poolSize, round
        s.startCount, s.releaseInterval = 1, 1
        s.participants = { { playerID = 7, playerName = "local player", status = "RACING", startSlot = 1 } }
        s.propCatalog = { { model = "rocks", config = "rock2", enabled = true } }
        s.poolPlan = {}
        for idx = 1, poolSize do
            s.poolPlan[idx] = {
                index = idx, ownerID = 7, model = "rocks", config = "rock2",
                status = "PLANNED", generation = 1, sessionId = sessionId, round = round, planEpoch = s.epoch,
            }
        end
        return s
    end
    local function attachNetworkIDs(state)
        for idx, slot in ipairs(state.poolPlan) do
            local vid = propVIDBase + idx
            slot.networkVID, slot.status = idx, "HELD"
            propRegistry[vid].serverVID = idx
            propRegistry[vid].remoteVID = vid
            propRegistry[vid].vid = vid
        end
    end

    resetPadHarness()
    segmentRise = 30
    local mixed = buildPlanState("mixed-catalog-props", "Bumps", 0, "PREPARING", 1, 3, 1)
    local candidates = {
        { model = "rocks", config = "rock7", height = 0.005, speedTolerance = 0.15,
            releaseSpeedByTrack = { Bumps = 22, ["Straight Up"] = 26 } },
        { model = "steel_coil", config = "2ton_brass", height = 0.48, speedTolerance = 0.05, landingOffset = 0.02 },
        { model = "steel_coil", config = "2ton_alu", height = 0.56, speedTolerance = 0.15, landingOffset = 0.02 },
    }
    mixed.propCatalog = {}
    for index, candidate in ipairs(candidates) do
        mixed.poolPlan[index].model, mixed.poolPlan[index].config = candidate.model, candidate.config
        mixed.propCatalog[index] = { model = candidate.model, config = candidate.config, enabled = true,
            measuredBounds = { z = candidate.model == "rocks" and 0.33 or candidate.height * 2 },
            centerToRef = { z = candidate.model == "rocks" and 0.16 or 0 },
            padSpeedTolerance = candidate.speedTolerance, padLandingOffset = candidate.landingOffset,
            releaseSpeedByTrack = candidate.releaseSpeedByTrack }
    end
    local originalSpawn = core_vehicles.spawnNewVehicle
    local checkedSpawns = {}
    core_vehicles.spawnNewVehicle = function(model, options)
        local config = options.config
        local allowed = runner.isSpawningProp(model, config)
        local wrongModel = runner.isSpawningProp("pickup", config)
        local wrongConfig = runner.isSpawningProp(model, "unknown")
        checkedSpawns[model .. "/" .. config] = allowed and not wrongModel and not wrongConfig
            and runner.isOwnedProp(nil, model) and not runner.isOwnedProp(nil, "pickup")
        return originalSpawn(model, options)
    end
    callbacks.avalancheState(mixed)
    core_vehicles.spawnNewVehicle = originalSpawn
    local mixedRecord = findUpvalue(runner.updateProps, "current")
    local avalanche = dofile(clientDir .. "avalanche.lua")
    expect("tracked Avalanche props are owned through the active runner instance",
        mixedRecord and avalanche.isOwnedProp(mixedRecord.props[1].vid, "rocks")
            and runner.isOwnedProp(tostring(mixedRecord.props[1].vid), "rocks")
            and not runner.isOwnedProp(-1, "rocks"))
    local stableOnPad = beamjoy_avalanchePropPool.stableOnPad
    local progressPropCycleReset = findUpvalue(beamjoy_avalanchePropCycle.update, "progressPropCycleReset")
    local resetDiagnostic = findUpvalue(beamjoy_avalanchePropCycle.update, "resetDiagnostic")
    local referenceHeightsMatch = mixedRecord and #mixedRecord.props == 3
    for index, candidate in ipairs(candidates) do
        local entry = mixedRecord and mixedRecord.props[index]
        referenceHeightsMatch = referenceHeightsMatch and entry
            and math.abs(entry.padReferenceHeight - candidate.height) < 0.001
        expect("exact spawning authorization for " .. candidate.model .. "/" .. candidate.config,
            checkedSpawns[candidate.model .. "/" .. candidate.config] == true)
        expect("catalog pad speed limit for " .. candidate.model .. "/" .. candidate.config,
            entry and entry.padSpeedTolerance == (candidate.speedTolerance or 0.05))
        expect("catalog release speed for " .. candidate.model .. "/" .. candidate.config,
            entry and entry.releaseSpeed == (candidate.releaseSpeedByTrack and 22 or nil))
        local expectedZ = entry.padPoint.surfaceZ
            + (candidate.landingOffset and candidate.height + candidate.landingOffset or 0.68)
        expect("spawn uses measured pad landing for " .. candidate.config,
            math.abs(propSpawnOptions[index].pos.z - expectedZ) < 0.001
                and math.abs(entry.padPoint.z - expectedZ) < 0.001
                and math.abs(entry.object.position.z - (candidate.landingOffset
                    and entry.padPoint.surfaceZ + candidate.height
                    or expectedZ - 0.68)) < 0.001)
        entry.networkVID = index
        propRegistry[entry.vid].serverVID = index
        propRegistry[entry.vid].remoteVID = entry.vid
        propRegistry[entry.vid].vid = entry.vid
        if index == 1 then
            local registeredProp = beamjoy_avalanchePropPool.registeredProp
            local ghostCalls, removedTasks, ghostTimer = {}, {}, nil
            beamjoy_vehicles.setGhostReason = function(vid, reason, state, force)
                ghostCalls[#ghostCalls + 1] = { vid, reason, state, force }
            end
            async = {
                removeTask = function(name) removedTasks[#removedTasks + 1] = name end,
                delayTask = function(callback, delay, name)
                    ghostTimer = { callback = callback, delay = delay, name = name }
                end,
            }
            entry.registered = false
            registeredProp(mixedRecord, entry)
            registeredProp(mixedRecord, entry)
            local startGhost = beamjoy_avalanchePropGhost.startAvalanchePropGhost
            expect("registration replaces generic ghost with a three-second Avalanche reason once",
                #ghostCalls == 5 and #removedTasks == 3
                    and removedTasks[1] == "ghostRespawnProtect-" .. entry.vid
                    and removedTasks[2] == "ghostRespawnProtectForce-" .. entry.vid
                    and removedTasks[3] == "avalanchePropGhost-" .. entry.vid
                    and ghostCalls[1][2] == "respawn" and ghostCalls[2][2] == "zone"
                    and ghostCalls[3][2] == "nonRacer" and ghostCalls[4][2] == "collisionsDisabled"
                    and ghostCalls[4][3] == false and ghostCalls[4][4] == true
                    and ghostCalls[5][2] == "avalancheProp" and ghostCalls[5][3] == true
                    and ghostTimer and ghostTimer.delay == 3000
                    and ghostTimer.name == "avalanchePropGhost-" .. entry.vid)
            local beforeRenewal = #ghostCalls
            startGhost(entry, 3)
            expect("renewing Avalanche ghost does not toggle it off in the same frame",
                #ghostCalls == beforeRenewal + 1 and ghostCalls[#ghostCalls][3] == true)
            startGhost(entry, 0)
            expect("zero-second ghost removes the timer and reason",
                ghostCalls[#ghostCalls][3] == false
                    and removedTasks[#removedTasks] == "avalanchePropGhost-" .. entry.vid)
            startGhost(entry, 3)
            async = nil
            startGhost(entry, 3)
            expect("missing timer API cannot leave an indefinite ghost",
                ghostCalls[#ghostCalls][3] == false)
            async = { removeTask = function(name) removedTasks[#removedTasks + 1] = name end }
            startGhost(entry, 3)
            expect("missing delayTask cannot leave an indefinite ghost",
                ghostCalls[#ghostCalls][3] == false)
            async = { removeTask = function(name) removedTasks[#removedTasks + 1] = name end,
                delayTask = function(callback, delay, name)
                    ghostTimer = { callback = callback, delay = delay, name = name }
                end }
            startGhost(entry, 3)
            ghostTimer.callback()
            expect("Avalanche ghost timer clears its own reason",
                ghostCalls[#ghostCalls][2] == "avalancheProp" and ghostCalls[#ghostCalls][3] == false)
            beamjoy_vehicles.setGhostReason, async = nil, nil
        end
        entry.cycle, entry.resetDeadlineAtMs = 2, nowMs + 5000
        local originalX, originalY, originalSurfaceZ = entry.padPoint.x,
            entry.padPoint.y, entry.padPoint.surfaceZ
        local resetting, resetStage = progressPropCycleReset(mixedRecord, entry, nowMs)
        local move = vehicleMoves[#vehicleMoves]
        local diagnostic = resetDiagnostic(entry)
        local spawnDirection = propSpawnOptions[index].rot.direction
        expect("cycle reset uses measured pad landing for " .. candidate.config,
            resetting == nil and resetStage == "cycle_reset_command_pending"
                and move.vehicle == entry.object and math.abs(move.position.z - expectedZ) < 0.001
                and move.position.x == originalX and move.position.y == originalY
                and entry.padPoint.surfaceZ == originalSurfaceZ
                and math.abs(diagnostic.z - move.position.z) < 0.001
                and math.abs(move.direction.x + spawnDirection.x) < 0.001
                and math.abs(move.direction.y + spawnDirection.y) < 0.001
                and entry.object.velocity:length() == 0)
        local velocity = vector(candidate.speedTolerance and 0.065 or 0.051, 0, 0)
        local padPosition = vector(entry.padPoint.x, entry.padPoint.y,
            entry.padPoint.surfaceZ + entry.padReferenceHeight)
        local object = { getPosition = function() return padPosition end,
            getVelocity = function() return velocity end }
        entry.padStableSinceMs, entry.lastPadSampleMs = nil, nil
        local first, firstReason = stableOnPad(entry, object, 1000)
        if candidate.speedTolerance and candidate.speedTolerance > 0.05 then
            expect("coil rest jitter keeps pad dwell for " .. candidate.config,
                first == nil and firstReason == "prop_pad_control_pending"
                    and stableOnPad(entry, object, 1500) == true)
            velocity = vector(0.16, 0, 0)
            local tooFast, tooFastReason = stableOnPad(entry, object, 1600)
            expect("coil motion above 0.15 m/s clears pad dwell for " .. candidate.config,
                tooFast == nil and tooFastReason == "prop_pad_unstable"
                    and entry.padStableSinceMs == nil)
        else
            expect(candidate.config .. " rejects motion above its strict pad speed limit",
                first == nil and firstReason == "prop_pad_unstable"
                    and entry.padStableSinceMs == nil)
        end
    end
    expect("mixed catalog pad reference heights derive from measured bounds", referenceHeightsMatch == true)
    local boundedPadSpeedTolerance = findUpvalue(beamjoy_avalanchePropPool.prepare, "boundedPadSpeedTolerance")
    expect("invalid pad speed limits fall back and excessive limits stay capped",
        boundedPadSpeedTolerance("bad") == 0.05 and boundedPadSpeedTolerance(nil) == 0.05
            and boundedPadSpeedTolerance(5.0) == 0.2 and boundedPadSpeedTolerance(0.01) == 0.05)
    expect("spawning authorization closes after the batch", not runner.isSpawningProp("steel_coil", "2ton_alu"))
    local ownedVid = mixedRecord.props[1].vid
    resetPadHarness()
    expect("cleaned Avalanche props are no longer owned",
        not avalanche.isOwnedProp(ownedVid, "rocks"))

    -- 1. Dense ~1.32 m spline tracks on both arenas (offsetX = 0 and 2600), no natural ground
    for _, arena in ipairs({
        { offsetX = 0, trackId = "Bumps", samples = 586, startZ = 250, rise = 200 },
        { offsetX = 2600, trackId = "Straight Up", samples = 427, startZ = 640.57, rise = 198 },
    }) do
        resetPadHarness()
        padMock.realisticTerrain = true
        padMock.denseCount, padMock.denseStep = arena.samples, 1.32
        padMock.startX, padMock.startY, padMock.startZ = 200, 0, arena.startZ
        if arena.trackId == "Straight Up" then
            padMock.customTriggers = {
                avalancheResetTrigger = {
                    getPosition = function() return { x = 185.459076 + arena.offsetX, y = 404.60672, z = 643.588684 } end,
                    getScale = function() return { x = 25.7749157, y = 3.55912304, z = 6.633008 } end,
                    rotationMatrix = { 0.973101139, -0.230378345, 0, 0.230378345, 0.973101139, 0, 0, 0, 1 },
                },
                avalancheResetTrigger1 = {
                    getPosition = function() return { x = 158.345215 + arena.offsetX, y = 308.204529, z = 636.93396 } end,
                    getScale = function() return { x = 433.176758, y = 1000, z = 6.633008 } end,
                    rotationMatrix = { 0.973101139, -0.230378345, 0, 0.230378345, 0.973101139, 0, 0, 0, 1 },
                },
            }
        end
        segmentRise = arena.rise
        local seq = 1
        local prevMatCount = 0
        for _ in pairs(padMock.materials) do prevMatCount = prevMatCount + 1 end
        -- Verify changing poolSize in LOBBY -> PREPARING (1 -> 4 -> 12) reuses one padMesh
        local lobbySwitch = buildPlanState("dense-switch-" .. arena.offsetX, arena.trackId, arena.offsetX,
            "LOBBY", 0, 1, seq)
        seq = seq + 1
        callbacks.avalancheState(lobbySwitch)
        callbacks.avalancheState(buildPlanState("dense-switch-" .. arena.offsetX, arena.trackId, arena.offsetX,
            "LOBBY", 0, 4, seq))
        seq = seq + 1
        local switchPrep = buildPlanState("dense-switch-" .. arena.offsetX, arena.trackId, arena.offsetX,
            "PREPARING", 1, 12, seq)
        callbacks.avalancheState(switchPrep)
        attachNetworkIDs(switchPrep)
        callbacks.avalancheState(switchPrep)
        seq = seq + 1
        nowMs = nowMs + 500
        runner.updateProps(mode.state)
        nowMs = nowMs + 500
        local switchReady = runner.updateProps(mode.state)
        expect("changing poolSize (1 -> 4 -> 12) before round start reuses single 12x10x1 padMesh at offsetX="
            .. arena.offsetX,
            switchReady == true and #propSpawnOptions == 12
                and padMock.createCalls == 1 and padMock.meshCreateCalls == 1 and padMock.reloadCalls == 1)
        callbacks.avalancheState({ active = false, sequence = seq })
        seq = seq + 1
        expect("arena teardown after poolSize-switch test cleans padMesh once",
            padMock.deleteCalls == 1 and padMock.reloadCalls == 2 and #padMock.collidableMeshes == 0)

        for roundIdx, poolSize in ipairs({ 1, 4, 12 }) do
            propObjects, propRegistry, propSpawnOptions = {}, {}, {}
            pendingReleaseAcks, releaseImpulses = {}, {}
            beamjoy_vehicles.vehicles = propRegistry
            local expectedBuilds = 1 + roundIdx
            local prep = buildPlanState("dense-" .. arena.offsetX, arena.trackId, arena.offsetX,
                "PREPARING", roundIdx, poolSize, seq)
            seq = seq + 1
            callbacks.avalancheState(prep)
            attachNetworkIDs(prep)
            callbacks.avalancheState(prep)
            nowMs = nowMs + 500
            runner.updateProps(mode.state)
            nowMs = nowMs + 500
            local readyOk = runner.updateProps(mode.state)
            local padMesh = padMock.activeMeshes[#padMock.activeMeshes]
            expect("dense track offsetX=" .. arena.offsetX .. " poolSize=" .. poolSize
                .. " prepares on ProceduralMesh pad",
                readyOk == true and #propSpawnOptions == poolSize and padMesh ~= nil
                    and padMock.missionGroup[padMesh] == true and padMesh.canSave == false
                    and verifyMeshWinding(padMesh))
            expect("round " .. roundIdx .. " reuses single padMesh without intra-round rebuild",
                padMock.createCalls == expectedBuilds and padMock.meshCreateCalls == expectedBuilds
                    and padMock.reloadCalls == expectedBuilds + roundIdx)
            local minLateral = math.huge
            for _, opt in ipairs(propSpawnOptions) do
                local lat = math.abs(opt.pos.x - (200 + arena.offsetX))
                if lat < minLateral then minLateral = lat end
            end
            -- Clearance is a lower bound: sampled terrain and slot spacing may place pads farther away.
            expect("pad slots keep >= 20 m clearance beyond track width at offsetX=" .. arena.offsetX
                .. " poolSize=" .. poolSize, minLateral >= segmentWidth * 0.5 + 20)
            local activeSt = buildPlanState("dense-" .. arena.offsetX, arena.trackId, arena.offsetX,
                "ACTIVE", roundIdx, poolSize, seq)
            seq = seq + 1
            for idx = 1, poolSize do
                activeSt.poolPlan[idx].networkVID = idx
                activeSt.poolPlan[idx].status = "HELD"
            end
            local firstAckIdx = #pendingReleaseAcks + 1
            callbacks.avalancheState(activeSt)
            for idx = firstAckIdx, firstAckIdx + poolSize - 1 do
                while #pendingReleaseAcks < idx do
                    nowMs = nowMs + 1000
                    runner.updateProps(activeSt)
                end
                confirmReleaseAck(idx)
            end
            runner.updateProps(activeSt)
            expect("dense track offsetX=" .. arena.offsetX .. " poolSize=" .. poolSize
                .. " releases all props with one impulse each",
                runner.isPoolReleased(activeSt) and #releaseImpulses == poolSize)
            local resSt = buildPlanState("dense-" .. arena.offsetX, arena.trackId, arena.offsetX,
                "RESULTS", roundIdx, poolSize, seq)
            seq = seq + 1
            callbacks.avalancheState(resSt)
        end
        local matCount = 0
        for _ in pairs(padMock.materials) do matCount = matCount + 1 end
        expect("pad material is reused across rounds/sessions", matCount == math.max(1, prevMatCount))
        callbacks.avalancheState({ active = false, sequence = seq })
        expect("arena teardown deletes padMesh and reloads collision once",
            padMock.deleteCalls == 4 and padMock.reloadCalls == 8 and #padMock.collidableMeshes == 0)
    end

    -- 2. Trigger rotation/scale clearance & bounds checks
    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
    local cos45 = math.sqrt(0.5)
    local triggerScale = require("ffi").new("struct { double x, y, z; }", 30, 30, 20)
    padMock.customTriggers = {
        avalancheResetTrigger = {
            getPosition = function() return { x = 255, y = 20, z = 265 } end,
            getScale = function() return triggerScale end,
            rotationMatrix = { cos45, -cos45, 0, cos45, cos45, 0, 0, 0, 1 },
        },
        avalancheResetTrigger1 = {
            getPosition = function() return { x = 200, y = 200, z = 245 } end,
            getScale = function() return { x = 10, y = 10, z = 4 } end,
        },
    }
    local sideFallback = buildPlanState("trigger-side-fallback", "Bumps", 0, "PREPARING", 1, 4, 1)
    callbacks.avalancheState(sideFallback)
    nowMs = nowMs + 500
    expect("rotated trigger with FFI scale on +right moves pad to -right",
        runner.updateProps(mode.state) == false and padMock.activeMeshes[1].pos.x < 200)

    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
    padMock.customTriggers = {
        avalancheResetTrigger = {
            getPosition = function() return { x = 235, y = 20, z = 265 } end,
            getScale = function() return { x = 30, y = 30, z = 20 } end,
            rotationMatrix = { cos45, -cos45, 0, cos45, cos45, 0, 0, 0, 1 },
        },
        avalancheResetTrigger1 = {
            getPosition = function() return { x = 165, y = 20, z = 265 } end,
            getScale = function() return { x = 30, y = 30, z = 20 } end,
            rotationMatrix = { cos45, -cos45, 0, cos45, cos45, 0, 0, 0, 1 },
        },
    }
    local bothBlocked = buildPlanState("trigger-both-blocked", "Bumps", 0, "PREPARING", 1, 4, 1)
    callbacks.avalancheState(bothBlocked)
    expect("blocking both sides with rotated triggers fails closed",
        mode.state.runtimeErrorCode == "pad_candidate_unavailable"
            and not activePrefab and not builderOrigin and #padMock.activeMeshes == 0)

    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
    padMock.startX = 1380
    local edgeSide = buildPlanState("bounds-edge-fallback", "Bumps", 0, "PREPARING", 1, 4, 1)
    callbacks.avalancheState(edgeSide)
    nowMs = nowMs + 500
    expect("pad outside arena bounds on +right flips to -right inside bounds",
        runner.updateProps(mode.state) == false and padMock.activeMeshes[1].pos.x <= 1400 - 5)

    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
    segmentWidth = 5000
    local outOfBounds = buildPlanState("bounds-both-outside", "Bumps", 0, "PREPARING", 1, 4, 1)
    callbacks.avalancheState(outOfBounds)
    expect("pad exceeding arena bounds on both sides fails closed",
        mode.state.runtimeErrorCode == "pad_candidate_unavailable"
            and not activePrefab and not builderOrigin and #padMock.activeMeshes == 0)

    -- 3. Fail-closed createObject / createMesh / reloadCollision / surface failures
    for _, faultCase in ipairs({ "create_object_nil", "create_mesh_failed", "reload_collision_failed" }) do
        resetPadHarness()
        padMock.realisticTerrain = true
        padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
        padMock.fault = faultCase
        local failState = buildPlanState("pad-fault-" .. faultCase, "Bumps", 0, "PREPARING", 1, 4, 1)
        callbacks.avalancheState(failState)
        expect(faultCase .. " fails closed and leaves no active track or padMesh",
            mode.state.runtimeErrorCode == "pad_candidate_unavailable"
                and not activePrefab and not builderOrigin and #padMock.collidableMeshes == 0)
    end

    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
    propFault = "surface_query_failed"
    local surfFail = buildPlanState("dense-surface-query-fail", "Bumps", 0, "COUNTDOWN", 1, 4, 1)
    callbacks.avalancheState(surfFail)
    nowMs = nowMs + 1500
    mode.onUpdate()
    expect("dense route surface query failure reports pad_surface_query_failed",
        mode.state.runtimeErrorCode == "pad_surface_query_failed")

    -- 4. Unknown-track fallback (short linear track with dense samples, gravity-only release) & terrain lift
    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.denseCount, padMock.denseStep, segmentRise = 120, 1.0, 25
    local unknownPrep = buildPlanState("unknown-dense", "Unknown Linear", 0, "PREPARING", 1, 4, 1)
    unknownPrep.propProfiles = nil
    callbacks.avalancheState(unknownPrep)
    attachNetworkIDs(unknownPrep)
    callbacks.avalancheState(unknownPrep)
    nowMs = nowMs + 500
    runner.updateProps(mode.state)
    nowMs = nowMs + 500
    expect("unknown short linear track with dense samples prepares on pad",
        runner.updateProps(mode.state) == true and #propSpawnOptions == 4)
    local unknownAct = buildPlanState("unknown-dense", "Unknown Linear", 0, "ACTIVE", 1, 4, 2)
    unknownAct.propProfiles = nil
    for idx = 1, 4 do
        unknownAct.poolPlan[idx].networkVID = idx
        unknownAct.poolPlan[idx].status = "HELD"
    end
    local unkAckStart = #pendingReleaseAcks + 1
    callbacks.avalancheState(unknownAct)
    for idx = unkAckStart, unkAckStart + 3 do
        while #pendingReleaseAcks < idx do
            nowMs = nowMs + 1000
            runner.updateProps(unknownAct)
        end
        confirmReleaseAck(idx)
    end
    runner.updateProps(unknownAct)
    expect("unknown dense linear track releases gravity-only with zero impulses",
        runner.isPoolReleased(unknownAct) and #releaseImpulses == 0)

    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.localTerrainZ = 272
    padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
    local hillState = buildPlanState("local-terrain-lift", "Unknown Linear", 0, "PREPARING", 1, 4, 1)
    hillState.propProfiles = nil
    callbacks.avalancheState(hillState)
    nowMs = nowMs + 500
    expect("arbitrary track lifts padTopZ above local terrain (272 -> >=274)",
        runner.updateProps(mode.state) == false and padMock.activeMeshes[1].pos.z >= 274)
    padMock.localTerrainZ = nil

    -- 5. Early rollback (#old.props == 0) and repeated pollRetiredProps retry cleanup
    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
    local earlyLobby = lobby("early-pad-rollback", 1, 0)
    callbacks.avalancheState(earlyLobby)
    expect("lobby apply creates padMesh and reloads collision once with zero props",
        padMock.createCalls == 1 and padMock.reloadCalls == 1 and #padMock.collidableMeshes == 1)
    callbacks.avalancheState({ active = false, sequence = 2 })
    expect("early rollback with #old.props == 0 deletes padMesh and reloads collision once",
        padMock.deleteCalls == 1 and padMock.reloadCalls == 2 and #padMock.collidableMeshes == 0
            and not activePrefab and not builderOrigin)

    resetPadHarness()
    padMock.realisticTerrain = true
    padMock.denseCount, padMock.denseStep, segmentRise = 150, 1.2, 30
    local retryPrep = buildPlanState("retry-pad-cleanup", "Bumps", 0, "PREPARING", 1, 4, 1)
    callbacks.avalancheState(retryPrep)
    attachNetworkIDs(retryPrep)
    callbacks.avalancheState(retryPrep)
    nowMs = nowMs + 500
    runner.updateProps(mode.state)
    nowMs = nowMs + 500
    assert(runner.updateProps(mode.state) == true)
    holdPropDeletion = true
    local retryLobby = lobby("retry-pad-cleanup", 2, 0)
    retryLobby.round = 1
    retryLobby.cleanupSessionId, retryLobby.cleanupRound, retryLobby.cleanupTicket = "retry-pad-cleanup", 1, 77
    callbacks.avalancheState(retryLobby)
    local reloadsAfterFirstCleanup = padMock.reloadCalls
    for _ = 1, 4 do
        nowMs = nowMs + 251
        mode.onUpdate()
    end
    expect("repeated pollRetiredProps retries do not repeat padMesh delete or reloadCollision",
        padMock.deleteCalls == 1 and padMock.reloadCalls == 2 and reloadsAfterFirstCleanup == 2
            and next(propObjects) ~= nil)
    holdPropDeletion = false
    nowMs = nowMs + 5001
    mode.onUpdate()
    expect("deferred prop cleanup finishes without repeating padMesh cleanup",
        padMock.deleteCalls == 1 and padMock.reloadCalls == 2 and next(propObjects) == nil)
    resetPadHarness()
end)()

mode.onServerLeave()
print("All Avalanche client spatial regression checks passed.")
