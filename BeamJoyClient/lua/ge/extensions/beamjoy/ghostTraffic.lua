-- SPDX-License-Identifier: GPL-3.0-only
local M = { dependencies = { "beamjoy_communications", "beamjoy_communications_ui", "beamjoy_ghostTrafficPool" } }
local base = "ge/extensions/beamjoy/ghostTraffic"
local roads = require(base .. "Roads")
local sim = require(base .. "Sim")
local render = require(base .. "Render")
local bake = require(base .. "Bake")
local EVENT, HANDLER = "BJGhostTrafficSnap", "beamjoy_ghostTraffic"
local INTERVAL = 1 / 5
local SIM_SLICES = 4
local MAX_SNAPSHOT_ROWS, SNAPSHOT_PART_SIZE = 1000, 50
local MAX_CATALOG = 8
local DENSITY_RAMP_SECONDS = 10
local DEFAULT_CATALOG = { { model = "simple_traffic", config = "vivace_base", weight = 100 } }
local active, generation, assignment, seq, elapsed = false, -1, nil, 0, 0
local simSlice, sliceDt = 1, {}
local pendingChunks, nextChunk = {}, 1
local settings, pendingSimChanges = {}, nil
local ghostSnapshotFlags = false
local densityScale, densityTarget, envPollAt = 1.0, 1.0, -1
local frames, received = {}, {}
local foci = {}
local handlers, listening = {}, false
local stateRequestHandler
local catalog, catalogSent, catalogConfirmed
local pendingCatalog, pendingCatalogGeneration
local ghostLoading, ghostPhase = false, nil
local announcedBake, announcedPool = false, false
local SERVICE_CONFIGS = { "_taxi", "delivery", "cargobox", "pickup_d45", "beamcom", "turboburger" }

local function isServiceConfig(config)
    for _, name in ipairs(SERVICE_CONFIGS) do
        if config:find(name, 1, true) then return true end
    end
    return false
end

local function vehicleModel(model)
    return type(model) == "string" and #model <= 64 and model:match("^[%w_%-]+$")
        and model ~= "unicycle" and model ~= "roof_crush_tester"
end

local function configKey(model, config)
    if type(config) ~= "string" then return end
    local prefix = "/vehicles/" .. model .. "/"
    if config:sub(1, #prefix) == prefix then config = config:sub(#prefix + 1) end
    config = config:gsub("%.pc$", "")
    if #config <= 128 and config:match("^[%w_%-][%w_%-%./]*$")
        and not config:find("..", 1, true) and not config:find("//", 1, true) and not config:find("/%.")
        and config:sub(-1) ~= "/" and config:lower():sub(-3) ~= ".pc" then
        return config
    end
end

local function readInfo(path)
    local ok, info = pcall(jsonReadFile, path)
    return ok and type(info) == "table" and info or {}
end

local function eligibleType(kind)
    return kind ~= "Trailer" and kind ~= "Prop"
end

local function buildCatalog(native, selection)
    selection = selection or native.data
    local models, weights = selection.models or {}, selection.weights or {}
    local smart = selection.smartSelection and #models == 1 and models[1] == "simple_traffic"
    local region = smart and native.getMapRegion()
    local vehicles = beamjoy_vehicles
    local modelTypes, sources, seenSource = {}, {}, {}
    local anyPositiveWeight = false
    for _, key in ipairs(models) do
        if type(key) == "string" and not seenSource[key] then
            seenSource[key] = true
            local weight = weights[key]
            weight = type(weight) == "number" and weight >= 0 and weight <= 10000 and weight or 100
            local candidates, byKey = {}, {}
            local function add(model, config, info)
                if not vehicleModel(model) then return end
                local directory = "/vehicles/" .. model .. "/"
                if modelTypes[model] == nil then
                    local cached = vehicles and vehicles.modelTypeCache
                    modelTypes[model] = (cached and cached[model]) or readInfo(directory .. "info.json").Type or false
                end
                local cfg = configKey(model, config)
                if not eligibleType(modelTypes[model]) or not cfg or cfg:lower():match("_parked$") then return end
                if model == "simple_traffic" and settings.ghostAllowServices == false and isServiceConfig(cfg:lower()) then return end
                local pair = model .. ":" .. cfg
                if byKey[pair] or not FS:fileExists(directory .. cfg .. ".pc") then return end
                local subdir, name = cfg:match("^(.*)/(.-)$")
                info = info or readInfo(directory .. (subdir and subdir .. "/" or "") .. "info_" .. (name or cfg) .. ".json")
                if not eligibleType(info.Type) or not eligibleType(info["Config Type"]) then return end
                local population = smart and native.getSmartSelectionWeight(info, region) or 1
                if not (population >= 0 and population < math.huge) then population = 0 end
                local entry = { model = model, config = cfg, key = pair, weight = population }
                candidates[#candidates + 1], byKey[pair] = entry, entry
            end
            local groupId = key:match("^vehGroup:(.+)$")
            if groupId then
                local group = native.vehGroups and native.vehGroups[groupId]
                for _, entry in ipairs(group and group.entries or {}) do
                    if type(entry) == "table" then add(entry.model, entry.config) end
                end
            elseif vehicleModel(key) then
                local data = vehicles and ((vehicles.allTrafficConfigs or {})[key] or (vehicles.allVehicleConfigs or {})[key])
                for cfg, info in pairs(data and data.configs or {}) do add(key, cfg, info) end
                for _, file in ipairs(FS:findFiles("/vehicles/" .. key .. "/", "*.pc", 0, false, false) or {}) do
                    add(key, file)
                end
            end
            if #candidates > 0 then
                table.sort(candidates, function(a, b)
                    if smart and a.weight ~= b.weight then return a.weight > b.weight end
                    return a.key < b.key
                end)
                local weighted = smart and candidates[1].weight > 0
                if weighted then
                    while candidates[#candidates].weight <= 0 do
                        byKey[candidates[#candidates].key] = nil
                        table.remove(candidates)
                    end
                end
                if key == "simple_traffic" then
                    local families, familyKeys, ordered = {}, {}, {}
                    local rounds = 0
                    for _, entry in ipairs(candidates) do
                        if not weighted then entry.weight = 1 end
                        local family = entry.config:match("^([^_/]+)") or entry.config
                        if entry.config:find("/", 1, true) then family = entry.model .. ":" .. family end
                        if not families[family] then
                            families[family] = {}
                            familyKeys[#familyKeys + 1] = family
                        end
                        local trims = families[family]
                        trims[#trims + 1] = entry
                        rounds = math.max(rounds, #trims)
                    end
                    table.sort(familyKeys, function(a, b)
                        local wa, wb = families[a][1].weight, families[b][1].weight
                        if weighted and wa ~= wb then return wa > wb end
                        return a < b
                    end)
                    for round = 1, rounds do
                        for _, family in ipairs(familyKeys) do
                            local entry = families[family][round]
                            if entry then ordered[#ordered + 1] = entry end
                        end
                    end
                    candidates = ordered
                elseif not weighted then
                    -- Visit the middle of each remaining range to spread picks across trims.
                    local ranges, ordered = { { 1, #candidates } }, {}
                    for _, range in ipairs(ranges) do
                        local first, last = range[1], range[2]
                        local middle = math.floor((first + last) / 2)
                        local entry = candidates[middle]
                        entry.weight = 1
                        ordered[#ordered + 1] = entry
                        if first < middle then ranges[#ranges + 1] = { first, middle - 1 } end
                        if middle < last then ranges[#ranges + 1] = { middle + 1, last } end
                    end
                    candidates = ordered
                end
                sources[#sources + 1] = { key = key, weight = weight, candidates = candidates, byKey = byKey, next = 1, picks = 0 }
                anyPositiveWeight = anyPositiveWeight or weight > 0
            end
        end
    end
    table.sort(sources, function(a, b) return a.key < b.key end)
    local chosen, seen, representedModels = {}, {}, {}
    local cap = math.max(8, math.min(12, math.floor(settings.ghostCatalogCap or MAX_CATALOG)))
    while #chosen < cap do
        local best, bestScore
        for _, source in ipairs(sources) do
            local entry = source.candidates[source.next]
            while entry and seen[entry.key] do
                source.next = source.next + 1
                entry = source.candidates[source.next]
            end
            if entry and (source.weight > 0 or not anyPositiveWeight) then
                local firstPick = source.picks == 0
                local bestFirstPick = best and best.picks == 0
                local score = (anyPositiveWeight and source.weight or 1) / (source.picks + 1)
                if not best or (firstPick and not bestFirstPick) or (firstPick == bestFirstPick and score > bestScore) then
                    best, bestScore = source, score
                end
            end
        end
        if not best then break end
        if best.picks == 0 then
            for index = best.next, #best.candidates do
                local alternative = best.candidates[index]
                if not representedModels[alternative.model] then
                    best.candidates[best.next], best.candidates[index] = alternative, best.candidates[best.next]
                    break
                end
            end
        end
        local entry = best.candidates[best.next]
        chosen[#chosen + 1], seen[entry.key], best.picks = entry, true, best.picks + 1
        representedModels[entry.model] = true
    end
    if #chosen == 0 then return DEFAULT_CATALOG end
    local totals, maxWeight = {}, 0
    for _, source in ipairs(sources) do
        local total = 0
        for _, entry in ipairs(chosen) do
            local candidate = source.byKey[entry.key]
            if candidate then total = total + candidate.weight end
        end
        if total > 0 then
            for _, entry in ipairs(chosen) do
                local candidate = source.byKey[entry.key]
                if candidate then
                    local weight = (totals[entry.key] or 0) +
                        (anyPositiveWeight and source.weight or 1) * (candidate.weight / total)
                    totals[entry.key], maxWeight = weight, math.max(maxWeight, weight)
                end
            end
        end
    end
    local result = {}
    for i, entry in ipairs(chosen) do
        result[i] = { model = entry.model, config = entry.config, weight = math.max(1, totals[entry.key] / maxWeight * 10000) }
    end
    return result
end

local function useCatalog(entries)
    catalog = entries
    sim.setCatalog(entries)
    bake.setCatalog(entries)
    beamjoy_ghostTrafficPool.setCatalog(entries)
end

local function acceptCatalog(gen, entries)
    if type(gen) ~= "number" or gen < generation or type(entries) ~= "table" or #entries == 0 then return end
    if gen > generation then
        if not pendingCatalogGeneration or gen >= pendingCatalogGeneration then
            pendingCatalog, pendingCatalogGeneration = entries, gen
        end
        return
    end
    if catalogConfirmed or not active then return end
    -- The host has already installed the proposed catalog. Keep its bake queue.
    if not catalogSent then useCatalog(entries) end
    catalogConfirmed = true
    if assignment then assignment.selection = nil end
end

local function publishState()
    beamjoy_communications_ui.send("BJGhostTrafficState", active)
end

local function applySettings(values, maxGhosts)
    settings = values or { ghostMaxGhosts = maxGhosts or settings.ghostMaxGhosts }
    sim.setSettings(values)
    render.setSettings(values)
    beamjoy_ghostTrafficPool.setSettings(values)
end

local function setGhostLoading(busy, phase)
    local ui, native = uiHelpers, beamjoy_traffic
    if busy then
        if not ui or not beamjoy_lang then return end
        if not ghostLoading and (not native or native.isNativeIdle()) then
            ghostLoading = true
            ui.applyLoading(true)
        end
        if ghostPhase == phase then return end
        ghostPhase = phase
        if phase == "baking" and not announcedBake then
            announcedBake = true
            ui.toastInfo(beamjoy_lang.translate("beamjoy.ghostTraffic.baking"))
        elseif phase == "spawning" and not announcedPool then
            announcedPool = true
            ui.toastInfo(beamjoy_lang.translate("beamjoy.ghostTraffic.spawningPool"))
        end
    else
        ghostPhase = nil
        if not ghostLoading then return end
        ghostLoading = false
        if ui and (not native or native.isNativeIdle()) then ui.applyLoading(false) end
    end
end

local function resetLoading()
    setGhostLoading(false)
    announcedBake, announcedPool = false, false
end

local function acceptState(state)
    if state.generation < generation then return end
    if state.generation > generation or not state.active then resetLoading() end
    if state.generation > generation then
        generation = state.generation
        assignment, seq, elapsed = nil, 0, 0
        simSlice, sliceDt = 1, {}
        pendingChunks, nextChunk = {}, 1
        foci = {}
        frames, received = {}, {}
        sim.reset()
        catalog, catalogSent, catalogConfirmed = nil, false, false
        pendingSimChanges = nil
        beamjoy_ghostTrafficPool.clear()
        if state.reset then
            bake.setCatalog(nil)
            render.reset()
        end
        if state.active then beamjoy_ghostTrafficPool.start(generation, render) end
    end
    active = state.active
    if state.ghostSnapshotFlags ~= nil then ghostSnapshotFlags = state.ghostSnapshotFlags == true end
    if active and state.catalogConfirmed then acceptCatalog(state.generation, state.catalog) end
    if pendingCatalogGeneration and pendingCatalogGeneration <= generation then
        acceptCatalog(pendingCatalogGeneration, pendingCatalog)
        pendingCatalog, pendingCatalogGeneration = nil, nil
    end
    applySettings(state.settings, state.maxGhosts)
    if not active then
        pendingChunks, nextChunk = {}, 1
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
        acceptState({ active = true, generation = data.generation, maxGhosts = data.maxGhosts, reset = data.reset,
            settings = data.settings, ghostSnapshotFlags = data.ghostSnapshotFlags,
            catalog = data.catalog, catalogConfirmed = data.catalogConfirmed })
    else
        if data.ghostSnapshotFlags ~= nil then ghostSnapshotFlags = data.ghostSnapshotFlags == true end
        applySettings(data.settings, data.maxGhosts)
    end
    if data.catalogConfirmed then acceptCatalog(data.generation, data.catalog) end
    if data.catalogConfirmed or catalogConfirmed or catalogSent then data.selection = nil end
    if not assignment then seq = 0 end
    assignment, pendingSimChanges, elapsed = data, {}, 0
    simSlice, sliceDt = 1, {}
    pendingChunks, nextChunk = {}, 1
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
    elseif assignment then
        setFoci(rows)
    end
end

local function sendSnapshot()
    local includeFlags = ghostSnapshotFlags == true and settings.ghostEmissiveLights == true
    local rows = sim.snapshot(includeFlags)
    local rowCount = math.min(#rows, MAX_SNAPSHOT_ROWS)
    local count = math.max(1, math.ceil(rowCount / SNAPSHOT_PART_SIZE))
    seq = seq + 1
    pendingChunks, nextChunk = {}, 1
    for part = 1, count do
        local chunk = {}
        for i = (part - 1) * SNAPSHOT_PART_SIZE + 1, math.min(part * SNAPSHOT_PART_SIZE, rowCount) do
            chunk[#chunk + 1] = rows[i]
        end
        pendingChunks[part] = { generation, seq, part, count, chunk }
    end
end

local function flushSnapshotChunks()
    local count = #pendingChunks
    local remaining = count - nextChunk + 1
    if remaining == 0 then return end
    -- Drain larger batches in at most three frames, including at low frame rates.
    local budget = math.min(remaining, count > 4 and math.ceil(count / 3) or 1)
    for _ = 1, budget do
        local data = jsonEncode(pendingChunks[nextChunk])
        if #data < 3800 then TriggerServerEvent(EVENT, data) end
        nextChunk = nextChunk + 1
    end
    if nextChunk > #pendingChunks then pendingChunks, nextChunk = {}, 1 end
end

local function getSignals()
    local ts = extensions and extensions.core_trafficSignals
    if ts and ts.getMapNodeSignals then
        local ok, signals = pcall(ts.getMapNodeSignals)
        if ok and type(signals) == "table" then return signals end
    end
    return nil
end

local function updateObstacles(poolVehicles)
    local obstacles = poolVehicles or beamjoy_ghostTrafficPool.collectVehicles(true)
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
            if not nearby then
                if obstacles == poolVehicles then
                    obstacles = {}
                    for i = 1, vehicleCount do obstacles[i] = poolVehicles[i] end
                end
                obstacles[#obstacles + 1] = { x = x, y = y }
            end
        end
    end
    sim.setObstacles(obstacles)
    if sim.setSignals then sim.setSignals(getSignals()) end
end

local function updateDensity(dt)
    local pct = settings.ghostNightDensityPct or 100
    if pct >= 100 then
        densityTarget, envPollAt = 1.0, -1
    else
        envPollAt = envPollAt - dt
        if envPollAt <= 0 then
            envPollAt = 1.0
            local factor = 0
            local env = core_environment
            local light = env and env.getLightState and env.getLightState()
            local tod = env and env.getTimeOfDay and env.getTimeOfDay()
            local hour
            if type(tod) == "table" and type(tod.time) == "number" and tod.time == tod.time and math.abs(tod.time) < math.huge then
                hour = tod.time <= 1 and ((tod.time * 24 + 12) % 24) or (tod.time % 24)
            end
            if hour then
                if hour >= 20 or hour < 5 then
                    factor = 1.0
                elseif (hour >= 5 and hour < 7) or (hour >= 18 and hour < 20) then
                    factor = 0.5
                end
            elseif type(light) == "table" and light.isNight == true then
                factor = 1.0
            end
            pct = math.max(50, math.min(100, pct))
            densityTarget = 1.0 - (1.0 - pct / 100) * factor
        end
    end
    local step = 0.5 / DENSITY_RAMP_SECONDS * math.max(0, dt)
    if densityScale < densityTarget then
        densityScale = math.min(densityTarget, densityScale + step)
    elseif densityScale > densityTarget then
        densityScale = math.max(densityTarget, densityScale - step)
    end
end

local function update(dt, dtSim)
    local cameraPosition = getCameraPosition()
    local playerVehicle = beamjoy_ghostTrafficPool.getOwnPlayerVehicle()
    local pos = playerVehicle and playerVehicle:getPosition()
    local roadReady = roads.build()
    if roadReady and roads.beginFrame then roads.beginFrame() end
    local native = beamjoy_traffic
    if assignment and not catalogConfirmed and not catalogSent and native then
        useCatalog(buildCatalog(native, assignment.selection))
        assignment.selection = nil
        catalogSent = true
        beamjoy_communications.send("ghostTrafficCatalog", generation, catalog)
    end
    local canBake = roadReady and native and native.data.backend == "ghost" and native.isNativeIdle()
    local bakePosition = pos or cameraPosition
    local shapes = catalog and bake.update(dt, bakePosition, canBake) or {}
    local canSpawn = canBake and catalogConfirmed and shapes.default ~= nil
    local poolVehicles = beamjoy_ghostTrafficPool.update(dt, pos, nil, roadReady, canSpawn, playerVehicle)
    if assignment then
        updateDensity(dt)
        if roadReady and pendingSimChanges then
            sim.restore(assignment.lastSnapshot)
            for _, apply in pairs(pendingSimChanges) do apply() end
            pendingSimChanges = nil
            assignment.lastSnapshot = nil
        end
        if roadReady then
            local stepDt = dtSim or dt
            for slice = 1, SIM_SLICES do sliceDt[slice] = math.min(0.15, (sliceDt[slice] or 0) + stepDt) end
            if simSlice == 1 then updateObstacles(poolVehicles) end
            sim.advanceStep(sliceDt[simSlice], simSlice, SIM_SLICES)
            sliceDt[simSlice] = 0
            simSlice = simSlice % SIM_SLICES + 1
        end
        elapsed = elapsed + dt
        if elapsed >= INTERVAL and (roadReady or not assignment.lastSnapshot or #assignment.lastSnapshot == 0) then
            elapsed = elapsed % INTERVAL
            if roadReady and catalog then
                sim.fill(settings.ghostMaxGhosts or 120, settings.ghostGhostsPerPlayer, settings.ghostAutoDistribute, densityScale)
            end
            if nextChunk > #pendingChunks then sendSnapshot() end
        end
        flushSnapshotChunks()
    end
    if roadReady then render.update(dt, cameraPosition, shapes) end
    local phase = (catalog and bake.getStatus(bakePosition, canBake))
        or beamjoy_ghostTrafficPool.getStatus(pos, canSpawn)
    setGhostLoading(phase ~= nil, phase)
end

local function onUpdate(dt, dtSim)
    if not active then return end
    local ok, err = pcall(update, dt, dtSim)
    if not ok then
        setGhostLoading(false)
        error(err, 0)
    end
end

local function clear()
    resetLoading()
    active, generation, assignment = false, -1, nil
    pendingSimChanges = nil
    ghostSnapshotFlags = false
    densityScale, densityTarget, envPollAt = 1.0, 1.0, -1
    simSlice, sliceDt = 1, {}
    pendingChunks, nextChunk = {}, 1
    catalog, catalogSent, catalogConfirmed = nil, false, false
    pendingCatalog, pendingCatalogGeneration = nil, nil
    frames, received = {}, {}
    foci = {}
    sim.reset()
    beamjoy_ghostTrafficPool.clear()
    applySettings(nil, 120)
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
    handlers[3] = beamjoy_communications.addHandler("ghostTrafficRefused", function(key)
        uiHelpers.toastError(beamjoy_lang.translate(key))
    end)
    handlers[#handlers + 1] = beamjoy_communications.addHandler("ghostTrafficCatalog", acceptCatalog)
    for name, handler in pairs(beamjoy_ghostTrafficPool.handlers()) do
        handlers[#handlers + 1] = beamjoy_communications.addHandler(name, handler)
    end
    handlers[#handlers + 1] = beamjoy_communications.addHandler("ghostTrafficSimPause", function(gen, id, pose)
        if not assignment or gen ~= generation then return end
        if pendingSimChanges then
            pendingSimChanges[id] = function() sim.pause(id, pose) end
        else
            sim.pause(id, pose)
        end
    end)
    handlers[#handlers + 1] = beamjoy_communications.addHandler("ghostTrafficSimResume", function(gen, id, x, y, yaw, speed, cfgIdx)
        if not assignment or gen ~= generation then return end
        if pendingSimChanges then
            pendingSimChanges[id] = function() sim.resume(id, x, y, yaw, speed, cfgIdx) end
        else
            sim.resume(id, x, y, yaw, speed, cfgIdx)
        end
    end)
    stateRequestHandler = beamjoy_communications_ui.addHandler("BJGhostTrafficStateRequest", publishState)
end

local function unload()
    clear()
    for _, id in ipairs(handlers) do beamjoy_communications.removeHandler(id) end
    handlers = {}
    if stateRequestHandler then
        local ui = beamjoy_communications_ui
        if ui.removeHandler then
            ui.removeHandler(stateRequestHandler)
        elseif ui.handlers then
            -- BeamJoy v2.0.1 exposes the handler registry directly.
            ui.handlers[stateRequestHandler] = nil
        end
        stateRequestHandler = nil
    end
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
M.isActive = function() return active end
return M
