-- SPDX-License-Identifier: GPL-3.0-only
local M = { dependencies = { "beamjoy_communications", "beamjoy_communications_ui", "beamjoy_ghostTrafficPool" } }
local base = "ge/extensions/beamjoy/ghostTraffic"
local roads = require(base .. "Roads")
local sim = require(base .. "Sim")
local render = require(base .. "Render")
local bake = require(base .. "Bake")
local EVENT, HANDLER = "BJGhostTrafficSnap", "beamjoy_ghostTraffic"
local INTERVAL = 1 / 3
local META_INTERVAL, META_LIMIT = 5, 300
local active, generation, assignment, seq, elapsed = false, -1, nil, 0, 0
local maxGhosts, restorePending = 120, false
local frames, received, metadata = {}, {}, {}
local foci = {}
local handlers, listening = {}, false
local pendingMeta, seenMeta, metaElapsed = {}, {}, 0

local function publishState()
    beamjoy_communications_ui.send("BJGhostTrafficState", active)
end

local function acceptState(state)
    if state.generation < generation then return end
    if state.generation > generation then
        generation = state.generation
        assignment, seq, elapsed = nil, 0, 0
        foci = {}
        frames, received, metadata = {}, {}, {}
        pendingMeta, seenMeta, metaElapsed = {}, {}, 0
        sim.reset()
        restorePending = false
        beamjoy_ghostTrafficPool.clear()
        if state.reset then render.reset() end
        if state.active then beamjoy_ghostTrafficPool.start(generation, render) end
    end
    active = state.active
    maxGhosts = state.maxGhosts or maxGhosts
    if not active then
        beamjoy_ghostTrafficPool.clear()
        bake.reset()
        render.reset()
        roads.reset()
    end
    publishState()
end

local function setFoci(rows)
    foci = rows or {}
    sim.setFoci(foci)
end

local function hostAssign(data)
    if data.generation < generation then return end
    if data.generation > generation then
        acceptState({ active = true, generation = data.generation, maxGhosts = data.maxGhosts, reset = data.reset })
    end
    assignment, restorePending, seq, elapsed = data, true, 0, 0
    setFoci(data.foci)
end

local function onPacket(data)
    if not active or type(data) ~= "string" or #data >= 3800 then return end
    local ok, packet = pcall(jsonDecode, data)
    if not ok or type(packet) ~= "table" then return end
    local kind, gen, sequence, part, count, chunk = packet[1], packet[2], packet[3], packet[4], packet[5], packet[6]
    if type(gen) ~= "number" or type(sequence) ~= "number" or type(part) ~= "number" or type(count) ~= "number" or gen ~= generation or (kind ~= "snapshot" and kind ~= "foci") or sequence % 1 ~= 0 or part % 1 ~= 0 or count % 1 ~= 0 or part < 1 or count < 1 or part > count or
        sequence <= (received[kind] or -1) or type(chunk) ~= "table" then return end
    local frame = frames[kind]
    if frame and sequence < frame.sequence then return end
    if not frame or frame.sequence ~= sequence then
        frame = { sequence = sequence, count = count, parts = {}, remaining = count }
        frames[kind] = frame
    end
    if frame.parts[part] or frame.count ~= count then return end
    frame.parts[part], frame.remaining = chunk, frame.remaining - 1
    if frame.remaining ~= 0 then return end
    local rows = {}
    for _, p in ipairs(frame.parts) do
        for _, row in ipairs(p) do rows[#rows + 1] = row end
    end
    received[kind], frames[kind] = sequence, nil
    if kind == "snapshot" then
        render.receive(rows)
        local relevant = {}
        for _, row in ipairs(rows) do relevant[row[1]] = metadata[row[1]] end
        metadata = relevant
    elseif assignment then
        setFoci(rows)
    end
end

local function sendSnapshot()
    local rows = sim.snapshot()
    local partSize = 50
    local count = math.max(1, math.ceil(#rows / partSize))
    seq = seq + 1
    for part = 1, count do
        local chunk = {}
        for i = (part - 1) * partSize + 1, math.min(part * partSize, #rows) do
            chunk[#chunk + 1] = rows[i]
        end
        local data = jsonEncode({ generation, seq, part, count, chunk })
        if #data < 3800 then TriggerServerEvent(EVENT, data) end
    end
end

local function getSignals()
    local ts = extensions and extensions.core_trafficSignals
    if ts and ts.getMapNodeSignals then
        local ok, signals = pcall(ts.getMapNodeSignals)
        if ok and type(signals) == "table" then return signals end
    end
    return nil
end

local function updateObstacles()
    local obstacles = beamjoy_ghostTrafficPool.collectVehicles(true)
    local covered = {}
    for _, obstacle in ipairs(obstacles) do
        if obstacle.playerId then covered[obstacle.playerId] = true end
    end
    local vehicleCount = #obstacles
    for _, focus in ipairs(foci) do
        local pid, x, y = focus[1], focus[2], focus[3]
        if not covered[pid] then
            local nearby = false
            for i = 1, vehicleCount do
                local car = obstacles[i]
                if (car.x - x) ^ 2 + (car.y - y) ^ 2 < 3 ^ 2 then
                    nearby = true
                    break
                end
            end
            if not nearby then obstacles[#obstacles + 1] = { x = x, y = y } end
        end
    end
    sim.setObstacles(obstacles)
    if sim.setSignals then sim.setSignals(getSignals()) end
end

local function onUpdate(dt, dtSim)
    if not active then return end
    local cameraPosition = getCameraPosition()
    local playerVehicle = be:getPlayerVehicle(0)
    local pos = playerVehicle and playerVehicle:getPosition()
    local roadReady = roads.build()
    if roadReady and roads.beginFrame then roads.beginFrame() end
    local native = beamjoy_traffic
    local canBake = roadReady and native and native.data.backend == "ghost" and native.isNativeIdle()
    local shape = bake.update(dt, pos or cameraPosition, canBake)
    beamjoy_ghostTrafficPool.update(dt, pos, cameraPosition, roadReady, canBake and shape ~= nil)
    if assignment then
        if roadReady and restorePending then
            restorePending = false
            sim.restore(assignment.lastSnapshot)
        end
        if roadReady then
            updateObstacles()
            sim.advance(math.min(dtSim or dt, 0.15))
        end
        elapsed = elapsed + dt
        if elapsed >= INTERVAL and (roadReady or #assignment.lastSnapshot == 0) then
            elapsed = elapsed % INTERVAL
            local ids = roadReady and sim.fill(maxGhosts) or {}
            for _, id in ipairs(ids) do
                if not seenMeta[id] then
                    seenMeta[id] = true
                    pendingMeta[#pendingMeta + 1] = id
                end
            end
            sendSnapshot()
        end
        metaElapsed = metaElapsed + dt
        if metaElapsed >= META_INTERVAL and #pendingMeta > 0 then
            local batch, remaining = {}, {}
            for i, id in ipairs(pendingMeta) do
                local target = i <= META_LIMIT and batch or remaining
                target[#target + 1] = id
            end
            beamjoy_communications.send("ghostTrafficMeta", generation, batch)
            pendingMeta, metaElapsed = remaining, 0
        end
    end
    if roadReady then render.update(dt, cameraPosition, shape) end
end

local function clear()
    active, generation, assignment = false, -1, nil
    frames, received, metadata = {}, {}, {}
    foci = {}
    pendingMeta, seenMeta, metaElapsed = {}, {}, 0
    sim.reset()
    beamjoy_ghostTrafficPool.clear()
    render.reset()
    roads.reset()
    bake.reset()
    publishState()
end

local function onInit()
    if not listening and AddEventHandler then
        AddEventHandler(EVENT, onPacket, HANDLER)
        listening = true
    end
    handlers[1] = beamjoy_communications.addHandler("ghostTrafficState", acceptState)
    handlers[2] = beamjoy_communications.addHandler("ghostTrafficHostAssign", hostAssign)
    handlers[3] = beamjoy_communications.addHandler("ghostTrafficMeta", function(gen, ids, model, paint)
        if gen == generation and model == "simple_traffic" and type(ids) == "table" then
            for _, id in ipairs(ids) do metadata[id] = { model = model, paint = paint } end
        end
    end)
    handlers[4] = beamjoy_communications.addHandler("ghostTrafficRefused", function(key)
        uiHelpers.toastError(beamjoy_lang.translate(key))
    end)
    for name, handler in pairs(beamjoy_ghostTrafficPool.handlers()) do
        handlers[#handlers + 1] = beamjoy_communications.addHandler(name, handler)
    end
    handlers[#handlers + 1] = beamjoy_communications.addHandler("ghostTrafficSimPause", function(gen, id)
        if assignment and gen == generation then sim.pause(id) end
    end)
    handlers[#handlers + 1] = beamjoy_communications.addHandler("ghostTrafficSimResume", function(gen, id, x, y, yaw, speed)
        if assignment and gen == generation then sim.resume(id, x, y, yaw, speed) end
    end)
    beamjoy_communications_ui.addHandler("BJGhostTrafficStateRequest", publishState)
end

local function unload()
    clear()
    for _, id in ipairs(handlers) do beamjoy_communications.removeHandler(id) end
    handlers = {}
    if listening and RemoveEventHandler then RemoveEventHandler(EVENT, HANDLER) end
    listening = false
end

M.onInit = onInit
M.onUpdate = onUpdate
M.onClientEndMission = clear
M.onServerLeave = clear
M.onExtensionUnloaded = unload
M.hideGhost = render.hideGhost
M.showGhost = render.showGhost
M.getPose = render.getPose
M.getMeta = function(id) return metadata[id] end
M.isActive = function() return active end
return M
