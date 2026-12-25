local M = { dependencies = {
    "beamjoy_avalancheDiagnostics",
    "beamjoy_avalanchePlacement",
    "beamjoy_avalanchePropGhost",
    "beamjoy_avalanchePropPool",
    "beamjoy_avalanchePropCycle",
} }
local current

local function finiteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function cleanup()
    beamjoy_avalancheDiagnostics.clearPendingSince()
    local old = current
    if not old then return true end
    old.ready = false
    beamjoy_avalanchePropPool.retire(current)
    local failed = false
    if old.prefabSpawned and not old.prefabRemoved then
        if type(removePrefab) == "function" then
            local ok, result = pcall(removePrefab, old.trackName)
            if ok and result ~= false then old.prefabRemoved = true
            else failed = true; beamjoy_avalancheDiagnostics.cleanupError("removePrefab", ok and "returned false" or result) end
        else
            failed = true; beamjoy_avalancheDiagnostics.cleanupError("removePrefab", "API unavailable")
        end
    end
    if old.builder and not old.trackRemoved then
        if type(old.builder.removeTrack) == "function" then
            local ok, result = pcall(old.builder.removeTrack)
            if ok and result ~= false then old.trackRemoved = true
            else failed = true; beamjoy_avalancheDiagnostics.cleanupError("builder.removeTrack", ok and "returned false" or result) end
        else
            failed = true; beamjoy_avalancheDiagnostics.cleanupError("builder.removeTrack", "API unavailable")
        end
    end
    if old.padMesh and not old.padMeshDeleted then
        local delOk, delRes = pcall(function()
            if type(simObjectExists) ~= "function" or simObjectExists(old.padMesh) then
                return old.padMesh:delete()
            end
            return true
        end)
        if delOk and delRes ~= false then
            old.padMeshDeleted = true
            old.padMesh = nil
            old.padSpec = nil
        else
            failed = true
            beamjoy_avalancheDiagnostics.cleanupError("deletePadMesh", delOk and "returned false" or delRes)
        end
    end
    if old.padMeshDeleted and not old.padMeshRemoved then
        local reloadOk, reloadRes = true, true
        if be and type(be.reloadCollision) == "function" then
            reloadOk, reloadRes = pcall(function() return be:reloadCollision() end)
        end
        if reloadOk and reloadRes ~= false then
            old.padMeshRemoved = true
        else
            failed = true
            beamjoy_avalancheDiagnostics.cleanupError("reloadPadCollision", reloadOk and "returned false" or reloadRes)
        end
    end
    local propsRemoved = beamjoy_avalanchePropPool.pollRetiredProps(old)
    if failed or not propsRemoved then return false end
    current = nil
    return true
end

local function getCurrent()
    return current
end

local function updatePropsImpl(state)
    local old = current
    local ready, result, assignedPlan = beamjoy_avalanchePropPool.prepare(old, state, getCurrent)
    if not assignedPlan then return ready, result end
    return beamjoy_avalanchePropCycle.update(old, state, assignedPlan)
end

function M.onPropReleaseAck(...)
    return beamjoy_avalanchePropCycle.onPropReleaseAck(current, ...)
end

function M.requestPropCycleReset(state, vehicleId)
    return beamjoy_avalanchePropCycle.requestPropCycleReset(current, state, vehicleId)
end

function M.onPropCycleResetAck(...)
    return beamjoy_avalanchePropCycle.onPropCycleResetAck(current, ...)
end

function M.placeForRound(state)
    return beamjoy_avalanchePlacement.placeForRound(state, M.isTrackReady(state) and current.route)
end

function M.onParticipantHoldAck(...)
    return beamjoy_avalanchePlacement.onParticipantHoldAck(...)
end

function M.releaseParticipantHold(state)
    return beamjoy_avalanchePlacement.releaseParticipantHold(state)
end

function M.hasPendingReturn(state)
    return beamjoy_avalanchePlacement.hasPendingReturn(state)
end

function M.abandonReturn()
    return beamjoy_avalanchePlacement.abandonReturn()
end

function M.isReturnVehicleGone()
    return beamjoy_avalanchePlacement.isReturnVehicleGone()
end

function M.returnToSavedPosition(state)
    return beamjoy_avalanchePlacement.returnToSavedPosition(state)
end

function M.crossedFinish()
    return beamjoy_avalanchePlacement.crossedFinish(current and current.ready and current.route)
end

function M.getProgressSnapshot()
    return beamjoy_avalanchePlacement.getProgressSnapshot(current and current.ready and current.route)
end

function M.stop()
    beamjoy_avalancheDiagnostics.reset()
    return cleanup()
end
local function copyPoint(point)
    if type(point) ~= "table" then return nil end
    return { x = point.x, y = point.y, z = point.z }
end
function M.getRouteSnapshot()
    local record = current
    local route = record and record.route
    if not record or not record.ready or type(route) ~= "table" then return nil end
    local snapshot = {
        trackId = record.trackId,
        sessionId = record.sessionId,
        start = copyPoint(route.start),
        finish = copyPoint(route.finish),
        forward = type(route.forward) == "table" and { x = route.forward.x, y = route.forward.y } or nil,
        length = route.length,
        finishWidth = route.finishWidth,
        finishHeight = route.finishHeight or 25,
        spawns = {},
    }
    if not snapshot.start or not snapshot.finish or not snapshot.forward then return nil end
    for i, spawn in ipairs(route.spawns or {}) do
        snapshot.spawns[i] = copyPoint(spawn)
        if not snapshot.spawns[i] then return nil end
    end
    return snapshot
end
function M.isTrackReady(state)
    return current ~= nil and current.ready == true and state.active == true
        and current.sessionId == state.sessionId and current.trackId == state.trackId
        and current.offsetX == state.offsetX and (current.round == 0 or current.round == state.round)
end

function M.needsCleanup(state)
    return current ~= nil and (state.cleanupTrack or not M.isTrackReady(state))
end
function M.updateProps(state)
    return beamjoy_avalancheDiagnostics.update(state, updatePropsImpl)
end
function M.isPoolReleased(state)
    if not current or type(state) ~= "table" or current.sessionId ~= state.sessionId
        or current.propsRound ~= state.round or current.propsEpoch ~= tonumber(state.epoch)
        or state.phase ~= "ACTIVE" then return false end
    return beamjoy_avalanchePropCycle.poolInitiallyReleased(current)
end
function M.isSpawningProp(model, config)
    return beamjoy_avalanchePropPool.isSpawningProp(current, model, config)
end

function M.isOwnedProp(vid, model)
    return beamjoy_avalanchePropPool.isOwnedProp(current, vid, model)
end

function M.poolReplicasReady(state)
    return beamjoy_avalanchePropPool.poolReplicasReady(state)
end

function M.getActiveOwnedProp(state, vehicleId)
    return beamjoy_avalanchePropPool.getActiveOwnedProp(current, state, vehicleId)
end

-- ==== Prefab loading & track readiness ====
function M.apply(state)
    local id = type(state) == "table" and state.active and state.trackId
    local session = type(state) == "table" and state.sessionId
    if current then
        if not M.isTrackReady(state) then return false, beamjoy_avalancheDiagnostics.status("cleanup_failed") end
        current.round = state.round
        if type(state.propProfiles) == "table" and type(state.propProfiles[state.trackId]) == "table" then
            current.propProfile = state.propProfiles[state.trackId]
        end
        current.propGhostSec = tonumber(state.propGhostSec) or 3
        return true
    end
    local offsetX = state.offsetX
    if offsetX ~= 0 and offsetX ~= 2600 then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
    if type(id) ~= "string" or #id < 1 or #id > 64 or id:find("..", 1, true)
        or id:find("/", 1, true) or id:find("\\", 1, true) or not id:match("^[A-Za-z0-9 _%-]+$") then
        return false, beamjoy_avalancheDiagnostics.status("invalid_track_id")
    end
    local trackName = "beamjoy-avalanche-" .. tostring(session)
    local art = "art/" .. id
    local mapOk, map = pcall(function() return getCurrentLevelIdentifier and getCurrentLevelIdentifier() end)
    if not mapOk or type(map) ~= "string" or map == "" then return false, beamjoy_avalancheDiagnostics.status("map_unavailable") end
    if type(state.map) ~= "string" or state.map == "" then return false, beamjoy_avalancheDiagnostics.status("map_unavailable") end
    if state.map ~= map then return false, beamjoy_avalancheDiagnostics.status("wrong_map") end
    local ok, trackData = pcall(jsonReadFile, art .. ".json")
    if not ok or not trackData then return false, beamjoy_avalancheDiagnostics.status("content_unavailable") end
    if not beamjoy_avalanchePlacement.buildLinearRoute(trackData) then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
    if offsetX ~= 0 then
        local layout = trackData.beamjoyLayout
        if type(layout) ~= "table" or type(layout.spawns) ~= "table" or type(layout.finish) ~= "table"
            or not finiteNumber(layout.finish.x) then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
        for _, spawn in ipairs(layout.spawns) do
            if type(spawn) ~= "table" or not finiteNumber(spawn.x) then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
            spawn.x = spawn.x + offsetX
        end
        -- TrackBuilder's horizontal coordinates are quarter-scale. The layout uses world metres.
        trackData.subTrackPositions[1].x = trackData.subTrackPositions[1].x + offsetX / 4
        layout.finish.x = layout.finish.x + offsetX
    end
    local builder = extensions and extensions.util_trackBuilder_splineTrack
    if not builder and extensions and type(extensions.load) == "function" then
        pcall(extensions.load, "util_trackBuilder_splineTrack")
        builder = extensions.util_trackBuilder_splineTrack
    end
    if not builder or type(builder.load) ~= "function" or type(builder.removeTrack) ~= "function" then
        return false, beamjoy_avalancheDiagnostics.status("builder_unavailable")
    end
    local profile = type(state.propProfiles) == "table" and state.propProfiles[id] or nil
    local record = { trackId = id, sessionId = session, trackName = trackName, builder = builder,
        offsetX = offsetX, round = state.round, epoch = state.epoch,
        propsEpoch = tonumber(state.epoch) or tonumber(state.round) or 0, propProfile = profile,
        propGhostSec = tonumber(state.propGhostSec) or 3 }
    current = record
    local loaded, result = pcall(builder.load, trackData, true, nil, nil, true, false)
    if not loaded or result == false then return false, beamjoy_avalancheDiagnostics.status("track_load_failed") end
    local measured, route = pcall(beamjoy_avalanchePlacement.routeFromBuilder, builder)
    record.route = measured and route or nil
    if not record.route then return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry") end
    if not beamjoy_avalanchePlacement.applyLayout(record.route, trackData.beamjoyLayout) then
        return false, beamjoy_avalancheDiagnostics.status("unsupported_track_geometry")
    end
    record.prefabSpawned = true
    local spawned, result = pcall(spawnPrefab, trackName, art .. ".prefab.json",
        tostring(offsetX) .. " 0 0", "0 0 1", "1 1 1")
    if not spawned or result == nil or result == false then return false, beamjoy_avalancheDiagnostics.status("prefab_spawn_failed") end
    if offsetX ~= 0 then
        local checked, correct = pcall(beamjoy_avalanchePlacement.prefabTriggersMatch, id, offsetX)
        if not checked or not correct then return false, beamjoy_avalancheDiagnostics.status("prefab_spawn_failed") end
    end
    local padSpec, padErr = beamjoy_avalanchePlacement.choosePadSpec(record.route, offsetX, id)
    if not padSpec then return false, beamjoy_avalancheDiagnostics.status(padErr or "pad_candidate_unavailable") end
    local padMesh, meshErr = beamjoy_avalanchePlacement.createPadMesh(padSpec)
    if not padMesh then return false, beamjoy_avalancheDiagnostics.status(meshErr or "pad_candidate_unavailable") end
    record.padSpec = padSpec
    record.padMesh = padMesh
    record.ready = true
    return true
end
return M
