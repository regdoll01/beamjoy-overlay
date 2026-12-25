-- === FILE: BeamJoyClient/lua/ge/extensions/beamjoy/football.lua ===
--- Client-side mirror for Football : the current map's arena definitions (served as
--- `caches.footballArenas`, with `caches.footballArena` retained as a legacy compatibility key) and the live session snapshot /
--- lobby list the server broadcasts.
---
--- The gameplay half lives in footballRunner.lua (ball prop, teleports, freeze, goals). This module
--- deliberately does NOT touch the world : it only keeps what the Angular side needs (Activities >
--- Football panel and Config > Arenas > Football editor) and relays the start/join/ready/leave/cancel
--- actions, so those two never have to talk to footballRunner's private state.
---
--- Message contract (Lua -> Angular) :
---   BJFootballArenaInfo      trimmed arena summary
---   BJFootballSessions       lobby browser (`footballSessionsList`)
---   BJFootballSession        this client's participant snapshot, nil once it left/was removed
---   BJFootballSessionTick    compact live score/timer updates (no arena props)
---   BJFootballPropModels     installed PROP models + their configs, on demand for the arena editor
--- Angular -> Lua : BJFootballStart / Join / Ready / Leave / Cancel, the *Request re-push messages,
--- and BJFootballPropModelsRequest.

local M = {
    dependencies = { "beamjoy_communications", "beamjoy_vehicles" },

    ---@type table? selected editor arena ; nil while creating a new arena or when none exist
    data = nil,

    ---@type table[] current map's saved arenas
    arenas = {},

    ---@type integer? arena currently selected by the config editor
    selectedArenaId = nil,

    ---@type table[] open lobbies / live sessions, as broadcast by footballGrid.lua
    sessions = {},

    ---@type table[] per-arena availability records, as broadcast by footballGrid.lua
    arenaAvailability = {},

    ---@type table? last footballSessionUpdate snapshot for a session this client is in
    session = nil,
}

---@param arena table?
---@param team integer
---@return integer
local function spawnCount(arena, team)
    local spawns = arena and arena.teamSpawns and arena.teamSpawns[team]
    return type(spawns) == "table" and #spawns or 0
end

local function pushArenaInfo()
    local a = M.data
    local arenas = {}
    for _, arena in ipairs(M.arenas or {}) do
        arenas[#arenas + 1] = {
            id = arena.id,
            name = arena.name,
            enabled = arena.enabled == true,
            team1SpawnCount = spawnCount(arena, 1),
            team2SpawnCount = spawnCount(arena, 2),
        }
    end
    beamjoy_communications_ui.send("BJEditorFootballArenaList", arenas)
    beamjoy_communications_ui.send("BJFootballArenaInfo", {
        arenas = arenas,
        selectedArenaId = M.selectedArenaId,
        exists = a ~= nil,
        id = a and a.id or nil,
        name = a and a.name or nil,
        enabled = a ~= nil and a.enabled == true,
        ballModel = a and a.ballModel or nil,
        ballConfig = a and a.ballConfig or nil,
        vehiclePresetId = a and a.vehiclePresetId or nil,
        defaults = a and a.defaults or {},
        team1SpawnCount = spawnCount(a, 1),
        team2SpawnCount = spawnCount(a, 2),
    })
end

local function findArena(arenaId)
    local id = tonumber(arenaId)
    if not id then return nil end
    for _, arena in ipairs(M.arenas or {}) do
        if tonumber(arena.id) == id then return arena end
    end
end

local function selectEditorArena(arenaId)
    if arenaId == nil then
        M.selectedArenaId = nil
        M.data = nil
    else
        local arena = findArena(arenaId)
        if not arena then return false end
        M.selectedArenaId = tonumber(arena.id)
        M.data = arena
    end
    extensions.hook("onBJFootballArenaChanged")
    pushArenaInfo()
    return true
end

local function pushSessions()
    beamjoy_communications_ui.send("BJFootballSessions", M.sessions or {})
end

local function pushArenaAvailability()
    beamjoy_communications_ui.send("BJFootballArenaAvailability", M.arenaAvailability or {})
end

local function pushSession()
    beamjoy_communications_ui.send("BJFootballSession", M.session)
end

--- Sorted model list for the arena editor's ball picker. Installing props is the expensive part of
--- getAllVehicleConfigs' first call, so this only ever runs when the editor explicitly asks for it.
local function pushPropModels()
    local models = {}
    local ok, configs = pcall(beamjoy_vehicles.getAllVehicleConfigs, nil,
        { cars = false, trucks = false, props = true })
    if ok and type(configs) == "table" then
        for key, model in pairs(configs) do
            if type(key) == "string" and type(model) == "table" then
                local modelConfigs = {}
                for configKey, config in pairs(model.configs or {}) do
                    modelConfigs[#modelConfigs + 1] = {
                        value = tostring(configKey),
                        label = (config and config.label) or tostring(configKey),
                    }
                end
                table.sort(modelConfigs, function(a, b)
                    return a.label:lower() < b.label:lower()
                end)
                models[#models + 1] = {
                    value = key,
                    label = model.label or key,
                    configs = modelConfigs,
                }
            end
        end
    end
    table.sort(models, function(a, b) return a.label:lower() < b.label:lower() end)
    beamjoy_communications_ui.send("BJFootballPropModels", models)
end

---@param caches table
local function retrieveCache(caches)
    -- sendCache is partial. Prefer the new list key, but normalize the legacy single-object shape
    -- without writing anything back to BeamJoyData during load.
    if caches.footballArenas ~= nil or caches.footballArena ~= nil then
        local previousId = M.selectedArenaId
        local raw = caches.footballArenas
        if type(raw) ~= "table" then raw = nil end
        if raw then
            M.arenas = raw
        elseif type(caches.footballArena) == "table" then
            M.arenas = { caches.footballArena }
        else
            M.arenas = {}
        end
        local selected = findArena(previousId) or M.arenas[1]
        M.selectedArenaId = selected and tonumber(selected.id) or nil
        M.data = selected
        extensions.hook("onBJFootballArenaChanged")
        pushArenaInfo()
    end
end

local function normalizeArenaAvailability(raw)
    if type(raw) ~= "table" then return {} end
    local list = {}
    for key, entry in pairs(raw) do
        if type(entry) == "table" then
            local arenaId = entry.arenaId ~= nil and entry.arenaId or key
            if arenaId ~= nil then
                list[#list + 1] = {
                    arenaId = arenaId,
                    available = entry.available == true,
                    reason = entry.reason,
                }
            end
        end
    end
    table.sort(list, function(a, b)
        local na, nb = tonumber(a.arenaId), tonumber(b.arenaId)
        if na and nb and na ~= nb then return na < nb end
        return tostring(a.arenaId) < tostring(b.arenaId)
    end)
    return list
end

---@param list table?
---@param availability table?
local function onSessionsList(list, availability)
    M.sessions = type(list) == "table" and list or {}
    if type(availability) == "table" then
        M.arenaAvailability = normalizeArenaAvailability(availability)
    end
    pushSessions()
    pushArenaAvailability()
end

---@param session table?
local function onSessionUpdate(session)
    if type(session) ~= "table" then return end
    M.session = session
    pushSession()
end

local SESSION_TICK_FIELDS = {
    "state", "participantCount", "maxParticipants", "participantStats", "score", "scoreLimit", "ballEpoch", "ball",
    "lastTouch", "lastGoal", "resetReason", "kickoffFrozen", "kickoffFreezeSecondsLeft", "goalResetSecondsLeft",
    "countdownSecondsLeft", "gridReadySecondsLeft", "gridTimeoutSecondsLeft", "matchSecondsLeft",
}
local SESSION_TICK_CLEAR_FIELDS = {
    ball = true,
    lastTouch = true,
    lastGoal = true,
    resetReason = true,
    countdownSecondsLeft = true,
    gridReadySecondsLeft = true,
    gridTimeoutSecondsLeft = true,
    matchSecondsLeft = true,
}

--- Applies the compact server snapshot to a full session without losing the legacy false -> nil
--- clearing contract. The gameplay runner and lobby mirror share this to keep their state in sync.
---@param session table?
---@param tick table?
---@return boolean applied
local function applySessionTick(session, tick)
    if type(session) ~= "table" or type(tick) ~= "table" or session.id ~= tick.id then return false end
    for _, key in ipairs(SESSION_TICK_FIELDS) do
        local value = tick[key]
        if value ~= nil then
            if value == false and SESSION_TICK_CLEAR_FIELDS[key] then
                session[key] = nil
            else
                session[key] = value
            end
        end
    end
    return true
end

local function onSessionTick(tick)
    if not applySessionTick(M.session, tick) then return end
    -- Keep the Angular lobby panel's clock fresh without serializing/re-sending arena props.
    beamjoy_communications_ui.send("BJFootballSessionTick", tick)
end

---@param sessionId string
local function onSessionRemoved(sessionId)
    if not M.session or M.session.id ~= sessionId then return end
    M.session = nil
    pushSession()
end

---@param status boolean
local function onArenaDeleted(status)
    if status ~= true then return end
    -- The list cache is pushed before the delete acknowledgement. Re-select a remaining arena if
    -- the deleted entry was the editor's current selection.
    if M.selectedArenaId and not findArena(M.selectedArenaId) then
        local nextArena = M.arenas[1]
        M.selectedArenaId = nextArena and tonumber(nextArena.id) or nil
        M.data = nextArena
        extensions.hook("onBJFootballArenaChanged")
    end
    pushArenaInfo()
end

---@param sessionId string?
local function joinSession(sessionId)
    if type(sessionId) ~= "string" or #sessionId == 0 then return end
    beamjoy_communications.send("footballJoin", sessionId)
end

--- Readies up for the current session, reporting the vehicle the player is actually in (the server
--- shows it in the lobby, same as the other modes). A missing car just sends no model.
---@param ready boolean
local function setReady(ready)
    local session = M.session
    if not session then return end
    local own = beamjoy_vehicles.getCurrentOwn()
    local model = own and own.jbeam or nil
    beamjoy_communications.send("footballReady", session.id, ready == true, model)
end

local function onInit()
    beamjoy_communications.addHandler("sendCache", M.retrieveCache)
    beamjoy_communications.addHandler("footballSessionsList", onSessionsList)
    beamjoy_communications.addHandler("footballSessionUpdate", onSessionUpdate)
    beamjoy_communications.addHandler("footballSessionTick", onSessionTick)
    beamjoy_communications.addHandler("footballSessionRemoved", onSessionRemoved)
    beamjoy_communications.addHandler("footballArenaDeleted", onArenaDeleted)

    beamjoy_communications_ui.addHandler("BJFootballArenaInfoRequest", pushArenaInfo)
    beamjoy_communications_ui.addHandler("BJFootballSessionsRequest", function()
        beamjoy_communications.send("footballSessionsRequest")
        pushSessions()
        pushArenaAvailability()
    end)
    beamjoy_communications_ui.addHandler("BJFootballSessionStatusRequest", function()
        beamjoy_communications.send("footballSessionStatusRequest")
        pushSession()
    end)
    beamjoy_communications_ui.addHandler("BJFootballPropModelsRequest", pushPropModels)

    beamjoy_communications_ui.addHandler("BJFootballStart", function(arenaId, settings)
        beamjoy_communications.send("footballStart", tonumber(arenaId), settings or {})
    end)
    beamjoy_communications_ui.addHandler("BJFootballJoin", joinSession)
    beamjoy_communications_ui.addHandler("BJFootballReady", setReady)
    beamjoy_communications_ui.addHandler("BJFootballLeave", function()
        if M.session then beamjoy_communications.send("footballLeave", M.session.id) end
    end)
    beamjoy_communications_ui.addHandler("BJFootballCancel", function()
        if M.session then beamjoy_communications.send("footballCancel", M.session.id) end
    end)
end

--- Leaving / unloading : no stale snapshot or map-specific arena may survive into the next server.
local function cleanup()
    M.data = nil
    M.arenas = {}
    M.selectedArenaId = nil
    M.sessions = {}
    M.arenaAvailability = {}
    M.session = nil
end

M.onInit = onInit
M.retrieveCache = retrieveCache
M.pushArenaInfo = pushArenaInfo
M.pushSessions = pushSessions
M.pushArenaAvailability = pushArenaAvailability
M.pushSession = pushSession
M.pushPropModels = pushPropModels
M.selectEditorArena = selectEditorArena
M.applySessionTick = applySessionTick
M.onClientEndMission = cleanup
M.onServerLeave = cleanup

return M
