-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local EVENT = "BJGhostTrafficSnap"
local MAX_BYTES = 3799
local PART_SIZE = 50
local MAX_GHOSTS = 1000
local MAX_RELAYS_PER_SEC = 8
local HOST_TIMEOUT = 10
local FOCUS_GRACE = 10
local SPAWN_BUFFER = 20
local generation, sequence = 0, 0
local hostPID, lastReceived, incoming
local snapshot, foci, lastFoci, lastFociAt, ready = {}, {}, {}, {}, {}
local enabled, settings
local retryAt = {}
local relaySecond, relayed, metaSecond = 0, 0, nil
local DEFAULT_CATALOG = { { model = "simple_traffic", config = "vivace_base", weight = 100 } }
local catalog, catalogConfirmed = DEFAULT_CATALOG, false
local modelSettings

local grids = { "football", "escort", "avalanche", "race", "hunter", "infected", "derby" }
local blockedEvents = {
    raceFreeroamStart = true, busRunStarted = true, deliveryStart = true,
    deliveryConvoyCreate = true, deliveryConvoyJoin = true, deliveryConvoyStartNow = true,
}
local blockedCommands = {}
for _, mode in ipairs(grids) do
    blockedCommands[mode] = true
    for _, action in ipairs({ "Create", "Start", "StartNow", "Join", "Rejoin", "Spectate", "StaffAction" }) do
        blockedEvents[mode .. action] = true
    end
end

local function integer(value, min, max)
    return type(value) == "number" and value >= min and value <= max and value % 1 == 0
end

local numericSettings = {
    ghostMaxGhosts = { 120, 0, MAX_GHOSTS },
    ghostGhostsPerPlayer = { 120, 0, MAX_GHOSTS },
    ghostMaxRealVehicles = { 10, 1, 50 },
    ghostRealPoolSize = { 16, 1, 50 },
    ghostRealPerPlayer = { 10, 1, 50 },
    ghostSpawnRadius = { 340, 200, 600 },
    ghostPromoteDist = { 95, 45, 180 },
    ghostMinDist = { 0, 0, 500 },
    ghostAggression = { 0.30, 0.10, 1.00, true },
    ghostOvertake = { 0.30, 0.00, 1.00, true },
    ghostLampScale = { 25, 10, 300 },
    ghostLampDist = { 100, 50, 500 },
}

local function validNumber(value, rule)
    if not rule[4] then return integer(value, rule[2], rule[3]) end
    return type(value) == "number" and value >= rule[2] and value <= rule[3]
end

local function ghostSettings(config)
    local result = { ghostAllowServices = config.ghostAllowServices ~= false,
        ghostAutoDistribute = config.ghostAutoDistribute == true }
    for key, rule in pairs(numericSettings) do
        local value = config[key]
        result[key] = validNumber(value, rule) and value or rule[1]
    end
    result.ghostMinDist = math.min(result.ghostMinDist, result.ghostSpawnRadius - SPAWN_BUFFER)
    if config.ghostRealPoolSize == nil then
        result.ghostRealPoolSize = math.max(result.ghostMaxRealVehicles, result.ghostRealPoolSize)
    end
    return result
end

local function validPosition(value)
    return type(value) == "number" and math.abs(value) <= 1000000
end

local function getConfig()
    local stored = services_config.data.Traffic
    local config = ghostSettings(stored)
    config.enabled = stored.enabled == true
    config.backend = stored.backend == "ghost" and "ghost" or "native"
    return config
end

local function hasActiveMode()
    for _, name in ipairs(grids) do
        local grid = _G["services_" .. name .. "Grid"]
        if grid then
            if grid.hasSessions and grid.hasSessions() then return true end
            for _, session in pairs(grid.sessions or {}) do
                if session.state ~= "FINISHED" then return true end
            end
        end
    end
    return next(services_raceFreeroam and services_raceFreeroam.runs or {}) ~= nil or
        next(services_busRuns and services_busRuns.activeRuns or {}) ~= nil or
        next(services_deliveries and services_deliveries.jobs or {}) ~= nil or
        next(services_deliveries and services_deliveries.convoys or {}) ~= nil or
        next(services_freeroamChallenges and services_freeroamChallenges.lanes or {}) ~= nil
end

local function validateSettings(values)
    local config = getConfig()
    if values.backend ~= nil and values.backend ~= "native" and values.backend ~= "ghost"
        or values.ghostAllowServices ~= nil and type(values.ghostAllowServices) ~= "boolean"
        or values.ghostAutoDistribute ~= nil and type(values.ghostAutoDistribute) ~= "boolean" then
        return nil, "beamjoy.ghostTraffic.invalidSettings"
    end
    for key, rule in pairs(numericSettings) do
        local value = values[key]
        if value ~= nil then
            if not validNumber(value, rule) then return nil, "beamjoy.ghostTraffic.invalidSettings" end
            config[key] = value
        end
    end
    if config.ghostMinDist > config.ghostSpawnRadius - SPAWN_BUFFER
        or config.ghostRealPoolSize < config.ghostMaxRealVehicles then
        return nil, "beamjoy.ghostTraffic.invalidSettings"
    end
    local backend = values.backend or config.backend
    if type(values.enabled) == "boolean" then config.enabled = values.enabled end
    if backend == "ghost" and config.enabled and (config.backend ~= backend or values.enabled == true) and hasActiveMode() then
        return nil, "beamjoy.ghostTraffic.modeActive"
    end
    config.backend = backend
    if values.ghostAllowServices ~= nil then config.ghostAllowServices = values.ghostAllowServices end
    if values.ghostAutoDistribute ~= nil then config.ghostAutoDistribute = values.ghostAutoDistribute end
    return config
end

local function isActive()
    local config = getConfig()
    return config.enabled and config.backend == "ghost"
end

local function refuse(ctxt, key)
    if ctxt and ctxt.sender then
        communications_tx.sendToPlayer(ctxt.senderID, "ghostTrafficRefused", key or "beamjoy.ghostTraffic.modesDisabled")
    end
end

local function rejectModeEvent(key, ctxt, payload)
    if (blockedEvents[key] or (key == "dragState" and type(payload) == "table")) and isActive() then
        refuse(ctxt)
        return true
    end
    return false
end

local function rejectModeCommand(command, ctxt)
    if blockedCommands[command] and isActive() then
        refuse(ctxt)
        return true
    end
    return false
end

local function readPosition(playerID, numVid)
    local ok, raw, err = pcall(MP.GetPositionRaw, playerID, numVid)
    local pos = ok and type(raw) == "table" and raw.pos
    if (err == "" or err == nil) and type(pos) == "table" then
        local x, y = pos[1] or pos.x, pos[2] or pos.y
        if validPosition(x) and validPosition(y) then return x, y end
    end
end

local function position(player)
    local vehicles = player.vehicles or {}
    local currentVid = tonumber(player.currentVehicle)
    local current = currentVid and (vehicles[currentVid] or vehicles[tostring(currentVid)])
    if current and not current.isAi then
        local x, y = readPosition(player.playerID, currentVid)
        if x then return { x, y } end
    else
        currentVid = nil
    end

    local x, y, first
    for vid, vehicle in pairs(vehicles) do
        local numVid = tonumber(vid)
        if not vehicle.isAi and numVid and numVid ~= currentVid and (not first or numVid < first) then
            local px, py = readPosition(player.playerID, numVid)
            if px then x, y, first = px, py, numVid end
        end
    end
    if first then return { x, y } end
end

local function refreshFoci()
    local now = GetCurrentTime()
    for pid in pairs(foci) do
        if not ready[pid] then foci[pid], lastFoci[pid], lastFociAt[pid] = nil, nil, nil end
    end
    for _, player in pairs(services_players.players) do
        local pid = player.playerID
        if ready[pid] then
            local pos = position(player)
            if pos then
                foci[pid], lastFoci[pid], lastFociAt[pid] = pos, pos, now
            elseif lastFoci[pid] and lastFociAt[pid] and now - lastFociAt[pid] <= FOCUS_GRACE then
                foci[pid] = lastFoci[pid]
            else
                foci[pid], lastFoci[pid], lastFociAt[pid] = nil, nil, nil
            end
        end
    end
end

local function listFoci()
    local list = {}
    for pid, pos in pairs(foci) do list[#list + 1] = { pid, pos[1], pos[2] } end
    table.sort(list, function(a, b) return a[1] < b[1] end)
    return list
end

local function state(fullReset)
    return { active = enabled == true, generation = generation, hostPID = hostPID,
        maxGhosts = settings.ghostMaxGhosts, settings = settings,
        reset = fullReset, catalog = catalog, catalogConfirmed = catalogConfirmed }
end

local function rowsFor()
    local rows = {}
    for _, ghost in pairs(snapshot) do rows[#rows + 1] = ghost.pose end
    return rows
end

-- Fixed-size chunks leave room for the header even at the coordinate and ID limits.
-- A receiver replaces its AOI only after assembling the entire numbered frame.
local function encodeParts(kind, rows)
    local parts = {}
    local count = math.max(1, math.ceil(#rows / PART_SIZE))
    for part = 1, count do
        local chunk = {}
        for i = (part - 1) * PART_SIZE + 1, math.min(#rows, part * PART_SIZE) do
            chunk[#chunk + 1] = rows[i]
        end
        local data = utils_json.stringifyRaw({ kind, generation, sequence, part, count, chunk })
        if #data <= MAX_BYTES then parts[#parts + 1] = data end
    end
    return parts
end

local function emit(playerID, kind, rows)
    for _, data in ipairs(encodeParts(kind, rows)) do MP.TriggerClientEvent(playerID, EVENT, data) end
end

local function assignHost(playerID, fullReset)
    hostPID, lastReceived, incoming = playerID, GetCurrentTime(), nil
    generation, sequence = generation + 1, 0
    relayed, metaSecond = 0, nil
    local pool = services_ghostTrafficPool
    pool.reset(generation, hostPID, ready, foci, not fullReset,
        settings.ghostMaxRealVehicles, settings.ghostRealPoolSize, settings.ghostRealPerPlayer, settings.ghostPromoteDist)
    pool.setCatalog(generation, catalog)
    for _, ghost in pairs(snapshot) do ghost.mode = "GHOST" end
    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "ghostTrafficState", state(fullReset))
    if hostPID then
        communications_tx.sendToPlayer(hostPID, "ghostTrafficHostAssign",
            { generation = generation, lastSnapshot = rowsFor(), foci = listFoci(),
                maxGhosts = settings.ghostMaxGhosts, settings = settings,
                selection = modelSettings, catalog = catalog, catalogConfirmed = catalogConfirmed })
        pool.rebalance()
    end
end

local function chooseHost()
    if not enabled or hostPID then return end
    local candidate, order
    for pid, since in pairs(ready) do
        if GetCurrentTime() >= (retryAt[pid] or 0) and (not order or since < order) then
            candidate, order = pid, since
        end
    end
    if candidate then assignHost(candidate) end
end

local function reset()
    snapshot, retryAt = {}, {}
    catalog, catalogConfirmed = DEFAULT_CATALOG, false
    assignHost(nil, true)
end

local function onSlowUpdate()
    if not enabled then return end
    refreshFoci()
    if hostPID and GetCurrentTime() - lastReceived >= HOST_TIMEOUT then
        retryAt[hostPID] = GetCurrentTime() + HOST_TIMEOUT
        assignHost(nil)
    end
    chooseHost()
    if hostPID then emit(hostPID, "foci", listFoci()) end
    services_ghostTrafficPool.slowUpdate(foci)
end

local function copySelection(values, valueType)
    local result = {}
    if type(values) == "table" then
        for key, value in pairs(values) do
            if type(value) == valueType and (valueType ~= "number" or math.abs(value) < math.huge) then
                result[key] = value
            end
        end
    end
    return result
end

local function sameValues(a, b)
    for key, value in pairs(a) do if b[key] ~= value then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

local function settingsChanged()
    local conf = services_config.data.Traffic
    local config = ghostSettings(conf)
    local active = conf.enabled == true and conf.backend == "ghost"
    local selection = {
        models = copySelection(conf.models or { "simple_traffic" }, "string"),
        weights = copySelection(conf.weights, "number"),
        smartSelection = conf.smartSelection == true,
    }
    local selectionChanged = not modelSettings or not sameValues(modelSettings.models, selection.models)
        or not sameValues(modelSettings.weights, selection.weights)
        or modelSettings.smartSelection ~= selection.smartSelection
    modelSettings = selection
    local resetNeeded = enabled ~= active or (active and (selectionChanged
        or settings.ghostAllowServices ~= config.ghostAllowServices))
    local publishReset = resetNeeded and (active or enabled)
    local changed = not settings or not sameValues(settings, config)
    enabled, settings = active, config
    if publishReset then
        reset()
        onSlowUpdate()
    elseif active and changed then
        services_ghostTrafficPool.setSettings(config.ghostMaxRealVehicles, config.ghostRealPoolSize,
            config.ghostRealPerPlayer, config.ghostPromoteDist)
        communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "ghostTrafficState", state())
    end
end

local function onMapChanged()
    ready, foci, lastFoci, lastFociAt = {}, {}, {}, {}
    if enabled then reset() end
end

local serial = 0
local function clientReady(ctxt)
    if not ctxt.sender then return end
    local pid = ctxt.senderID
    if not ready[pid] then
        serial = serial + 1
        ready[pid] = serial
    end
    if enabled then
        communications_tx.sendToPlayer(pid, "ghostTrafficState", state())
        refreshFoci()
        chooseHost()
        services_ghostTrafficPool.clientReady(pid)
    end
end

local function onPlayerDisconnect(playerID)
    ready[playerID], foci[playerID], lastFoci[playerID], lastFociAt[playerID], retryAt[playerID] = nil, nil, nil, nil, nil
    services_ghostTrafficPool.disconnect(playerID)
    if not enabled then return end
    if not next(ready) then
        reset()
    elseif hostPID == playerID then
        hostPID = nil
        chooseHost()
        if not hostPID then assignHost(nil) end
    end
    services_ghostTrafficPool.rebalance()
end

local function validRow(row)
    if type(row) ~= "table" or #row ~= 6 or not integer(row[1], 1, 2147483647) or
        not integer(row[2], -10000000, 10000000) or not integer(row[3], -10000000, 10000000) or
        not integer(row[4], 0, 359) or not integer(row[5], 0, 1000) or not integer(row[6], 0, 255) then return nil end
    return { row[1], row[2], row[3], row[4], row[5], row[6] }
end

local function onCatalog(ctxt, gen, entries)
    if not enabled or not ctxt.sender or ctxt.senderID ~= hostPID or gen ~= generation or catalogConfirmed
        or type(entries) ~= "table" or #entries < 1 or #entries > 12 then return end
    local clean, seen = {}, {}
    for index, entry in pairs(entries) do
        if not integer(index, 1, #entries) or type(entry) ~= "table" then return end
        local model, config, weight = entry.model, entry.config, entry.weight
        if weight == nil then weight = 100 end
        -- Wire keys are relative to /vehicles/<model>/ and omit the .pc extension.
        if type(model) ~= "string" or #model > 64 or not model:match("^[%w_%-]+$")
            or type(config) ~= "string" or #config > 128 or not config:match("^[%w_%-][%w_%-%./]*$")
            or config:find("..", 1, true) or config:find("//", 1, true) or config:find("/%.")
            or config:sub(-1) == "/" or config:lower():sub(-3) == ".pc"
            or type(weight) ~= "number" or not (weight >= 1 and weight <= 10000) then return end
        local key = model .. ":" .. config
        if seen[key] then return end
        seen[key], clean[index] = true, { model = model, config = config, weight = weight }
    end
    for index = 1, #entries do if not clean[index] then return end end
    catalog, catalogConfirmed = clean, true
    services_ghostTrafficPool.setCatalog(generation, catalog)
    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "ghostTrafficCatalog", generation, catalog)
end

local function onSnapshot(playerID, data)
    if not enabled or playerID ~= hostPID or type(data) ~= "string" or #data > MAX_BYTES then return end
    local now = GetCurrentTime()
    if now ~= relaySecond then relaySecond, relayed = now, 0 end
    if relayed >= MAX_RELAYS_PER_SEC then return end
    local ok, packet = pcall(utils_json.parse, data)
    if not ok or type(packet) ~= "table" then return end
    local gen, seq, part, count, rows = packet[1], packet[2], packet[3], packet[4], packet[5]
    if gen ~= generation or not integer(seq, sequence + 1, 2147483647) or
        not integer(count, 1, MAX_GHOSTS / PART_SIZE) or not integer(part, 1, count) or
        type(rows) ~= "table" or #rows > PART_SIZE then return end
    if incoming and seq < incoming.seq then return end
    local cleanRows = {}
    for i, row in ipairs(rows) do
        cleanRows[i] = validRow(row)
        if not cleanRows[i] then return end
    end
    if not incoming or incoming.seq ~= seq then
        incoming = { seq = seq, count = count, parts = {}, received = 0 }
    end
    if incoming.count ~= count or incoming.parts[part] then return end
    incoming.parts[part] = cleanRows
    incoming.received = incoming.received + 1
    if incoming.received ~= count then return end
    local nextSnapshot, total, unlocked = {}, 0, 0
    for _, chunk in ipairs(incoming.parts) do
        for _, row in ipairs(chunk) do
            local id = row[1]
            total = total + 1
            if total > MAX_GHOSTS or nextSnapshot[id] then incoming = nil; return end
            local previous = snapshot[id]
            local locked = previous and previous.mode ~= "GHOST"
            if not locked then unlocked = unlocked + 1 end
            nextSnapshot[id] = { mode = previous and previous.mode or "GHOST", pose = locked and previous.pose or row }
        end
    end
    local previousUnlocked = 0
    for id, ghost in pairs(snapshot) do
        if ghost.mode == "GHOST" then
            previousUnlocked = previousUnlocked + 1
        elseif not nextSnapshot[id] then
            total = total + 1
            nextSnapshot[id] = ghost
            services_ghostTrafficPool.reconcileMissingPause(id)
        end
    end
    -- Keep leased vehicles and relay each step of a manual reduction.
    incoming = nil
    if total > settings.ghostMaxGhosts and unlocked > 0
        and (settings.ghostAutoDistribute or unlocked >= previousUnlocked) then return end
    snapshot, sequence, lastReceived = nextSnapshot, seq, now
    relayed = relayed + 1
    -- A shared row order makes the full ID list a stable key within this sequence.
    local orderedRows, cache = rowsFor(), {}
    local aoiSquared = (math.max(300, settings.ghostSpawnRadius + 135) + 75) ^ 2
    for pid in pairs(ready) do
        local focus = foci[pid] or lastFoci[pid]
        local rows, ids = orderedRows, {}
        if focus then
            rows = {}
            for _, row in ipairs(orderedRows) do
                if (row[2] / 10 - focus[1]) ^ 2 + (row[3] / 10 - focus[2]) ^ 2 <= aoiSquared then
                    rows[#rows + 1], ids[#ids + 1] = row, row[1]
                end
            end
        else
            for i, row in ipairs(orderedRows) do ids[i] = row[1] end
        end
        local idKey = table.concat(ids, ",")
        local parts = cache[idKey]
        if not parts then
            parts = encodeParts("snapshot", rows)
            cache[idKey] = parts
        end
        for _, data in ipairs(parts) do MP.TriggerClientEvent(pid, EVENT, data) end
    end
end

local function onMeta(ctxt, gen, ids)
    if not enabled or ctxt.senderID ~= hostPID or generation ~= gen or type(ids) ~= "table" or #ids > MAX_GHOSTS then return end
    local now = GetCurrentTime()
    if metaSecond == now then return end
    metaSecond = now
    local byModel = {}
    for _, id in ipairs(ids) do
        local ghost = integer(id, 1, 2147483647) and snapshot[id]
        if ghost then
            local model = (catalog[ghost.pose[6]] or catalog[1]).model
            local valid = byModel[model] or {}
            valid[#valid + 1] = id
            byModel[model] = valid
        end
    end
    for model, valid in pairs(byModel) do
        communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "ghostTrafficMeta", gen, valid, model, 1)
    end
end

local function setGhostMode(id, mode)
    local ghost = snapshot[id]
    if not ghost or (mode ~= "GHOST" and mode ~= "PROMOTING" and mode ~= "REAL") then return false end
    ghost.mode = mode
    return true
end

local function onInit()
    MP.RegisterEvent(EVENT, "_BJGhostTrafficSnapshot")
    _G._BJGhostTrafficSnapshot = onSnapshot
    communications_rx.addHandler("clientConnection", clientReady)
    communications_rx.addHandler("ghostTrafficMeta", onMeta)
    communications_rx.addHandler("ghostTrafficCatalog", onCatalog)
end

M.onInit = onInit
M.onSlowUpdate = function()
    if enabled == nil then settingsChanged() else onSlowUpdate() end
end
M.onMapChanged = onMapChanged
M.onPlayerDisconnect = onPlayerDisconnect
M.settingsChanged = settingsChanged
M.validateSettings = validateSettings
M.isActive = isActive
M.getConfig = getConfig
M.getSnapshot = function() return snapshot end
M.refreshFoci = refreshFoci
M.setGhostMode = setGhostMode
M.rejectModeEvent = rejectModeEvent
M.rejectModeCommand = rejectModeCommand
M.refuse = refuse
return M
