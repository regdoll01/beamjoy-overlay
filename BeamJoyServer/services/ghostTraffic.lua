-- SPDX-License-Identifier: GPL-3.0-only
local M = {}
local EVENT = "BJGhostTrafficSnap"
local AOI = 550
local MAX_BYTES = 3799
local PART_SIZE = 50
local HOST_TIMEOUT = 4
local generation, sequence = 0, 0
local hostPID, lastReceived, incoming
local snapshot, foci, lastFoci, ready = {}, {}, {}, {}
local enabled, maxGhosts
local retryAt = {}
local relaySecond, relayed, metaSecond = 0, 0, nil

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

local function validPosition(value)
    return type(value) == "number" and math.abs(value) <= 1000000
end

local function getConfig()
    local config = services_config.data.Traffic
    return {
        enabled = config.enabled == true,
        backend = config.backend == "ghost" and "ghost" or "native",
        ghostMaxGhosts = integer(config.ghostMaxGhosts, 0, 300) and config.ghostMaxGhosts or 120,
        ghostMaxRealVehicles = integer(config.ghostMaxRealVehicles, 1, 25) and config.ghostMaxRealVehicles or 10,
    }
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

local function validateSettings(settings)
    local config = getConfig()
    for _, key in ipairs({ "backend", "ghostMaxGhosts", "ghostMaxRealVehicles" }) do
        if settings[key] ~= nil then config[key] = settings[key] end
    end
    if (config.backend ~= "native" and config.backend ~= "ghost") or
        not integer(config.ghostMaxGhosts, 0, 300) or
        not integer(config.ghostMaxRealVehicles, 1, 25) then
        return nil, "beamjoy.ghostTraffic.invalidSettings"
    end
    if config.backend == "ghost" and (getConfig().backend ~= "ghost" or settings.enabled) and hasActiveMode() then
        return nil, "beamjoy.ghostTraffic.modeActive"
    end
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

local function position(player)
    local x, y, first
    local hasVehicle = false
    for vid, vehicle in pairs(player.vehicles or {}) do
        local numVid = tonumber(vid)
        if not vehicle.isAi and numVid then
            hasVehicle = true
            if not first or numVid < first then
                local ok, raw, err = pcall(MP.GetPositionRaw, player.playerID, numVid)
                local pos = ok and type(raw) == "table" and raw.pos
                if (err == "" or err == nil) and type(pos) == "table" then
                    local px, py = pos[1] or pos.x, pos[2] or pos.y
                    if validPosition(px) and validPosition(py) then x, y, first = px, py, numVid end
                end
            end
        end
    end
    if first then return { x, y }, true end
    return nil, hasVehicle
end

local function refreshFoci()
    for pid in pairs(foci) do
        if not ready[pid] then foci[pid], lastFoci[pid] = nil, nil end
    end
    for _, player in pairs(services_players.players) do
        local pid = player.playerID
        if ready[pid] then
            local pos, hasVehicle = position(player)
            if pos then
                foci[pid], lastFoci[pid] = pos, pos
            elseif hasVehicle and lastFoci[pid] then
                foci[pid] = lastFoci[pid]
            else
                foci[pid], lastFoci[pid] = nil, nil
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
        maxGhosts = maxGhosts, reset = fullReset }
end

local function rowsFor(playerID)
    local rows, focus = {}, playerID and (foci[playerID] or lastFoci[playerID]) or nil
    for _, ghost in pairs(snapshot) do
        local row = ghost.pose
        if not playerID or not focus or (row[2] / 10 - focus[1]) ^ 2 + (row[3] / 10 - focus[2]) ^ 2 <= AOI ^ 2 then
            rows[#rows + 1] = row
        end
    end
    return rows
end

-- Fixed-size chunks leave room for the header even at the coordinate and ID limits.
-- A receiver replaces its AOI only after assembling the entire numbered frame.
local function emit(playerID, kind, rows)
    local count = math.max(1, math.ceil(#rows / PART_SIZE))
    for part = 1, count do
        local chunk = {}
        for i = (part - 1) * PART_SIZE + 1, math.min(#rows, part * PART_SIZE) do
            chunk[#chunk + 1] = rows[i]
        end
        local data = utils_json.stringifyRaw({ kind, generation, sequence, part, count, chunk })
        if #data <= MAX_BYTES then MP.TriggerClientEvent(playerID, EVENT, data) end
    end
end

local function assignHost(playerID, fullReset)
    hostPID, lastReceived, incoming = playerID, GetCurrentTime(), nil
    generation, sequence = generation + 1, 0
    relayed, metaSecond = 0, nil
    local pool = services_ghostTrafficPool
    pool.reset(generation, hostPID, getConfig().ghostMaxRealVehicles, ready, foci, not fullReset)
    for _, ghost in pairs(snapshot) do ghost.mode = "GHOST" end
    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "ghostTrafficState", state(fullReset))
    if hostPID then
        communications_tx.sendToPlayer(hostPID, "ghostTrafficHostAssign",
            { generation = generation, lastSnapshot = rowsFor(), foci = listFoci(), maxGhosts = maxGhosts })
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

local maxRealVehicles
local function settingsChanged()
    local config = getConfig()
    local active = isActive()
    local changed = enabled ~= active or maxGhosts ~= config.ghostMaxGhosts or maxRealVehicles ~= config.ghostMaxRealVehicles
    local publish = changed and (active or enabled)
    enabled, maxGhosts = active, config.ghostMaxGhosts
    maxRealVehicles = config.ghostMaxRealVehicles
    if publish then
        reset()
        onSlowUpdate()
    end
end

local function onMapChanged()
    ready, foci, lastFoci = {}, {}, {}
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
    ready[playerID], foci[playerID], lastFoci[playerID], retryAt[playerID] = nil, nil, nil, nil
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

local function onSnapshot(playerID, data)
    if not enabled or playerID ~= hostPID or type(data) ~= "string" or #data > MAX_BYTES then return end
    local now = GetCurrentTime()
    if now ~= relaySecond then relaySecond, relayed = now, 0 end
    if relayed >= 5 then return end
    local ok, packet = pcall(utils_json.parse, data)
    if not ok or type(packet) ~= "table" then return end
    local gen, seq, part, count, rows = packet[1], packet[2], packet[3], packet[4], packet[5]
    if gen ~= generation or not integer(seq, sequence + 1, 2147483647) or
        not integer(count, 1, 6) or not integer(part, 1, count) or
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
    local nextSnapshot, total = {}, 0
    for _, chunk in ipairs(incoming.parts) do
        for _, row in ipairs(chunk) do
            local id = row[1]
            total = total + 1
            if total > maxGhosts or nextSnapshot[id] then incoming = nil; return end
            local previous = snapshot[id]
            local locked = previous and previous.mode ~= "GHOST"
            nextSnapshot[id] = { mode = previous and previous.mode or "GHOST", pose = locked and previous.pose or row,
                model = "simple_traffic", paint = 1 }
        end
    end
    for id, ghost in pairs(snapshot) do
        if ghost.mode ~= "GHOST" and not nextSnapshot[id] then
            total = total + 1
            if total > maxGhosts then incoming = nil; return end
            nextSnapshot[id] = ghost
        end
    end
    snapshot, sequence, lastReceived, incoming = nextSnapshot, seq, now, nil
    relayed = relayed + 1
    for pid in pairs(ready) do emit(pid, "snapshot", rowsFor(pid)) end
end

local function onMeta(ctxt, gen, ids)
    if not enabled or ctxt.senderID ~= hostPID or generation ~= gen or type(ids) ~= "table" or #ids > 300 then return end
    local now = GetCurrentTime()
    if metaSecond == now then return end
    metaSecond = now
    local valid = {}
    for _, id in ipairs(ids) do
        if integer(id, 1, 2147483647) then valid[#valid + 1] = id end
    end
    -- MVP uses one stock model with its stock paint. No client paths or material names cross the wire.
    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "ghostTrafficMeta", gen, valid, "simple_traffic", 1)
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
