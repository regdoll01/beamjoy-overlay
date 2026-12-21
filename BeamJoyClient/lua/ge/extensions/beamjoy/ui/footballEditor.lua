--- In-world Football arena editor. Thin host wrapper around the shared pointListEditor toolkit (same
--- pattern as ui/escortEditor.lua) : the shared editor owns the two team spawn lists, the ball spawn
--- point and the two goal centres/directions, while this file owns the arena's scalar half (name,
--- enabled, ball model/config, goal sizes, match defaults) plus the save/delete round-trip.
---
--- Multiple arenas per map (services/football.lua), each with the same layout the live session
--- snapshot carries : teamSpawns[1..2], ballSpawn {pos,dir}, goals[1..2] {pos,dir,width,height,depth},
--- defaults, props. Static arena props are preserved untouched : the editor does not place them yet.
---
--- Registered in ui/activityEditor.lua's editors list, and opened from Config > Arenas > Football.

local pointListEditor = require("ge/extensions/beamjoy/ui/pointListEditor")

---@class BJActivityEditorFootball: BJActivityEditor
local M = {
    id = nil,
    name = "",
    enabled = false,
    ballModel = "",
    ---@type string?
    ballConfig = nil,
    vehiclePresetId = nil,
    ---@type table
    defaults = {},
    ---@type {width: number, height: number, depth: number}[]
    goalSizes = {
        { width = 8, height = 3, depth = 2 },
        { width = 8, height = 3, depth = 2 },
    },
    ---@type table[] preserved static arena props
    props = {},
    bounds = nil,
}
---@type BJActivityEditorCommon?
local parent

local function clamp(value, min, max, fallback)
    value = tonumber(value) or fallback
    return math.clamp(value, min, max)
end

---@param value number
---@return number
local function round2(value)
    return math.floor(value * 100 + .5) / 100
end

---@param value string
---@return string
local function trim(value)
    return value:match("^%s*(.-)%s*$") or value
end

---@param value any
---@return number?
local function pointComponent(value)
    return tonumber(value)
end

--- Rounded copy of a point, nil when the item is missing any coordinate (a half-edited point must
--- never reach the server as a partial vector).
---@param p table?
---@return {x: number, y: number, z: number}?
local function roundPoint(p)
    if type(p) ~= "table" then return nil end
    local x, y, z = pointComponent(p.x), pointComponent(p.y), pointComponent(p.z)
    if not x or not y or not z then return nil end
    return { x = round2(x), y = round2(y), z = round2(z) }
end

---@param d table?
---@return {x: number, y: number, z: number}?
local function roundDirection(d)
    local p = roundPoint(d)
    if not p then return nil end
    local length = math.sqrt(p.x * p.x + p.y * p.y + p.z * p.z)
    if length < 1e-5 then return nil end
    return { x = p.x / length, y = p.y / length, z = p.z / length }
end

---@param item table?
---@return {pos: {x: number, y: number, z: number}, dir: {x: number, y: number, z: number}}?
local function roundSpawn(item)
    local pos = type(item) == "table" and roundPoint(item.pos) or nil
    local dir = type(item) == "table" and roundDirection(item.dir) or nil
    if not pos or not dir then return nil end
    return { pos = pos, dir = dir }
end

local function defaultGoalSize()
    return { width = 8, height = 3, depth = 2 }
end

local function normalizeDefaults(raw)
    raw = type(raw) == "table" and raw or {}
    return {
        matchDurationSec = math.floor(clamp(raw.matchDurationSec, 60, 3600, 300)),
        scoreLimit = math.floor(clamp(raw.scoreLimit, 1, 99, 5)),
        countdown = math.floor(clamp(raw.countdown, 3, 60, 5)),
        goalResetDelaySec = clamp(raw.goalResetDelaySec, 0, 30, 2),
        kickoffFreezeSec = clamp(raw.kickoffFreezeSec, 0, 15, 2),
        respawnFreezeSec = math.floor(clamp(raw.respawnFreezeSec, 0, 15, 2)),
        touchCooldownMs = math.floor(clamp(raw.touchCooldownMs, 50, 2000, 250)),
        goalDebounceSec = clamp(raw.goalDebounceSec, .5, 10, 2),
        allowJoinInProgress = raw.allowJoinInProgress == true,
        goalCollision = raw.goalCollision == true,
        gridReadyTimeout = math.floor(clamp(raw.gridReadyTimeout, 0, 120, 15)),
        gridTimeout = math.floor(clamp(raw.gridTimeout, 10, 600, 120)),
    }
end

local function cleanKey(value)
    local key = type(value) == "string" and value:gsub("[^%w_%-]", "") or ""
    if #key > 100 then key = key:sub(1, 100) end
    return key
end

local listEditor = pointListEditor.new({
    lists = {
        {
            key = "team1Spawns",
            labelKey = "beamjoy.window.config.tabs.footballArena.team1Spawn",
            color = BJColor(.2, .7, 1, .8),
            hasDir = true,
        },
        {
            key = "team2Spawns",
            labelKey = "beamjoy.window.config.tabs.footballArena.team2Spawn",
            color = BJColor(1, .25, .25, .8),
            hasDir = true,
        },
        {
            key = "ballSpawn",
            labelKey = "beamjoy.window.config.tabs.footballArena.ballSpawn",
            color = BJColor(1, 1, 1, .85),
            hasDir = true,
        },
        {
            key = "goal1",
            labelKey = "beamjoy.window.config.tabs.footballArena.goal1",
            color = BJColor(.2, .7, 1, .8),
            hasDir = true,
        },
        {
            key = "goal2",
            labelKey = "beamjoy.window.config.tabs.footballArena.goal2",
            color = BJColor(1, .25, .25, .8),
            hasDir = true,
        },
    },
    events = {
        listsUpdate = "BJEditorFootballArenaListsUpdate",
        activeUpdate = "BJEditorFootballArenaActiveUpdate",
        select = "BJEditorFootballArenaSelect",
        create = "BJEditorFootballArenaCreate",
        delete = "BJEditorFootballArenaDeletePoint",
        setToVehicle = "BJEditorFootballArenaSetToVehicle",
        teleportTo = "BJEditorFootballArenaTeleportTo",
        snapToGround = "BJEditorFootballArenaSnapToGround",
        snapMethod = "BJEditorFootballArenaSnapMethod",
        setSnapToGround = "BJEditorFootballArenaSetSnapToGround",
        setSnapMethod = "BJEditorFootballArenaSetSnapMethod",
        requestState = "BJEditorFootballArenaRequestState",
    },
    isActive = function() return parent ~= nil and parent.activeEditor == M end,
})

---@param caches table
local function pushMeta()
    local lists = listEditor.getLists()
    beamjoy_communications_ui.send("BJEditorFootballArenaMetaUpdate", {
        id = M.id,
        exists = M.id ~= nil,
        name = M.name,
        enabled = M.enabled,
        ballModel = M.ballModel,
        ballConfig = M.ballConfig,
        vehiclePresetId = M.vehiclePresetId,
        defaults = M.defaults,
        goalSizes = M.goalSizes,
        bounds = M.bounds,
        team1SpawnCount = #(lists.team1Spawns or {}),
        team2SpawnCount = #(lists.team2Spawns or {}),
        ballSpawnCount = #(lists.ballSpawn or {}),
        goal1Count = #(lists.goal1 or {}),
        goal2Count = #(lists.goal2 or {}),
    })
end

--- (Re)loads every editable field from the client's arena mirror. Shared by onOpen and
--- onArenaChanged (a save / delete landing while this editor is already open).
local function refresh()
    local arena = beamjoy_football.data or {}
    M.id = tonumber(arena.id)
    M.name = type(arena.name) == "string" and arena.name or ""
    M.enabled = arena.enabled == true
    M.ballModel = type(arena.ballModel) == "string" and arena.ballModel or ""
    M.ballConfig = type(arena.ballConfig) == "string" and arena.ballConfig or nil
    M.vehiclePresetId = tonumber(arena.vehiclePresetId)
    M.defaults = normalizeDefaults(arena.defaults)
    M.props = type(arena.props) == "table" and table.clone(arena.props) or {}
    M.bounds = type(arena.bounds) == "table" and table.deepcopy(arena.bounds) or nil

    local goals = type(arena.goals) == "table" and arena.goals or {}
    for team = 1, 2 do
        local goal = goals[team]
        M.goalSizes[team] = {
            width = clamp(goal and goal.width, 1, 100, 8),
            height = clamp(goal and goal.height, 1, 50, 3),
            depth = clamp(goal and goal.depth, .5, 30, 2),
        }
    end

    local teamSpawns = type(arena.teamSpawns) == "table" and arena.teamSpawns or {}
    listEditor.open({
        team1Spawns = type(teamSpawns[1]) == "table" and teamSpawns[1] or {},
        team2Spawns = type(teamSpawns[2]) == "table" and teamSpawns[2] or {},
        ballSpawn = arena.ballSpawn and { arena.ballSpawn } or {},
        goal1 = goals[1] and { goals[1] } or {},
        goal2 = goals[2] and { goals[2] } or {},
    })
    pushMeta()
end

local function onOpen()
    if not parent then return end
    if parent.activeEditor and parent.activeEditor ~= M then
        parent.activeEditor.onClose()
    end
    parent.activeEditor = M
    if not beamjoy_football.data and #(beamjoy_football.arenas or {}) > 0 then
        beamjoy_football.selectEditorArena(beamjoy_football.arenas[1].id)
    end
    beamjoy_communications_ui.send("BJEditorChangeTool", gizmo.tool)
    refresh()
end

local function onSelectArena(arenaId)
    if not parent or parent.activeEditor ~= M or listEditor.isDirty() then return end
    if beamjoy_football.selectEditorArena(tonumber(arenaId)) then refresh() end
end

local function onNewArena()
    if not parent or parent.activeEditor ~= M or listEditor.isDirty() then return end
    beamjoy_football.selectEditorArena(nil)
    refresh()
end

--- Fired by ui/activityEditor.lua when football.lua mirrors a fresh arena cache.
local function onArenaChanged()
    if not parent or parent.activeEditor ~= M then return end
    -- A cache refresh from another editor must not erase this editor's unsaved changes. The selected
    -- arena is still refreshed after our own save by its acknowledgement path below.
    if listEditor.isDirty() and
        (M.id == nil or (beamjoy_football.data and tonumber(beamjoy_football.data.id) == M.id)) then
        return
    end
    refresh()
end

---@param name string
local function onSetName(name)
    if not parent or parent.activeEditor ~= M then return end
    M.name = type(name) == "string" and trim(name):sub(1, 40) or ""
    pushMeta()
    listEditor.markDirty()
end

---@param enabled boolean
local function onSetEnabled(enabled)
    if not parent or parent.activeEditor ~= M then return end
    M.enabled = enabled == true
    pushMeta()
    listEditor.markDirty()
end

---@param model string
local function onSetBallModel(model)
    if not parent or parent.activeEditor ~= M then return end
    M.ballModel = cleanKey(model)
    pushMeta()
    listEditor.markDirty()
end

---@param config string?
local function onSetBallConfig(config)
    if not parent or parent.activeEditor ~= M then return end
    local key = cleanKey(config)
    M.ballConfig = #key > 0 and key or nil
    pushMeta()
    listEditor.markDirty()
end

local function onSetVehiclePreset(presetId)
    if not parent or parent.activeEditor ~= M then return end
    presetId = tonumber(presetId)
    if not presetId or presetId < 1 then
        M.vehiclePresetId = nil
    elseif beamjoy_vehiclePresets.getById(math.floor(presetId)) then
        M.vehiclePresetId = math.floor(presetId)
    else
        return
    end
    pushMeta()
    listEditor.markDirty()
end

---@param defaults table
local function onSetDefaults(defaults)
    if not parent or parent.activeEditor ~= M then return end
    M.defaults = normalizeDefaults(defaults)
    pushMeta()
    listEditor.markDirty()
end

---@param sizes table
local function onSetGoalSizes(sizes)
    if not parent or parent.activeEditor ~= M then return end
    if type(sizes) ~= "table" then return end
    for team = 1, 2 do
        local size = type(sizes[team]) == "table" and sizes[team] or defaultGoalSize()
        M.goalSizes[team] = {
            width = clamp(size.width, 1, 100, 8),
            height = clamp(size.height, 1, 50, 3),
            depth = clamp(size.depth, .5, 30, 2),
        }
    end
    pushMeta()
    listEditor.markDirty()
end

local function onSetBounds(bounds)
    if not parent or parent.activeEditor ~= M then return end
    if bounds == nil or bounds == false then
        M.bounds = nil
    elseif type(bounds) == "table" and type(bounds.center) == "table" then
        local center = roundPoint(bounds.center)
        local width, length, height, yaw = tonumber(bounds.width), tonumber(bounds.length),
            tonumber(bounds.height), tonumber(bounds.yaw)
        if not center or not width or not length or not height or not yaw or
            math.abs(center.x) > 1e6 or math.abs(center.y) > 1e6 or math.abs(center.z) > 1e6 or
            width ~= width or length ~= length or height ~= height or yaw ~= yaw or
            width == math.huge or length == math.huge or height == math.huge or
            yaw == math.huge or yaw == -math.huge or
            width < 2 or width > 2000 or length < 2 or length > 2000 or
            height < 2 or height > 500 or math.abs(yaw) > 36000 then return end
        M.bounds = { center = center, width = width, length = length, height = height, yaw = yaw % 360 }
    else return end
    pushMeta()
    listEditor.markDirty()
end

local function onCreateBounds()
    if not parent or parent.activeEditor ~= M then return end
    local own = beamjoy_vehicles.getCurrentOwn()
    local veh = own and own.veh
    if not veh then return end
    local pos = veh:getPosition()
    local dir = veh:getDirectionVector()
    onSetBounds({ center = { x = pos.x, y = pos.y, z = pos.z - 1 },
        width = 80, length = 120, height = 30,
        yaw = math.deg(math.atan2(dir.y, dir.x)) })
end

local function onUpdate()
    if listEditor.onUpdate then listEditor.onUpdate() end
    if not parent or parent.activeEditor ~= M or not M.bounds or not debugDrawer then return end
    local b = M.bounds
    local a = math.rad(b.yaw)
    local c, s = math.cos(a), math.sin(a)
    local corners = {}
    for z = 0, 1 do
        for _, pair in ipairs({ {-1,-1}, {1,-1}, {1,1}, {-1,1} }) do
            local x, y = pair[1] * b.width / 2, pair[2] * b.length / 2
            corners[#corners + 1] = vec3(b.center.x + x*c - y*s,
                b.center.y + x*s + y*c, b.center.z + z*b.height)
        end
    end
    local color = ColorF(1, .75, .1, .9)
    for i = 1, 4 do
        local nextI = i % 4 + 1
        debugDrawer:drawLine(corners[i], corners[nextI], color)
        debugDrawer:drawLine(corners[i+4], corners[nextI+4], color)
        debugDrawer:drawLine(corners[i], corners[i+4], color)
    end
end

--- Drops whatever prop the host is currently driving/spectating into the ball model + config. A
--- custom (unsaved) setup has no config key, so only the model is taken then.
local function onUseCurrentVehicle()
    if not parent or parent.activeEditor ~= M then return end
    local own = beamjoy_vehicles.getCurrentOwn()
    if not own then return end
    local config = own.veh and beamjoy_vehicles.getCurrentConfigIdentity(own.veh) or nil
    if config then
        M.ballModel = cleanKey(config.model)
        M.ballConfig = cleanKey(config.config)
        if #M.ballConfig == 0 then M.ballConfig = nil end
    else
        M.ballModel = cleanKey(own.jbeam)
        M.ballConfig = nil
    end
    pushMeta()
    listEditor.markDirty()
end

local function onSave()
    if not parent then return end
    local lists = listEditor.getLists()

    local team1 = {}
    for _, item in ipairs(lists.team1Spawns or {}) do
        local spawn = roundSpawn(item)
        if spawn then team1[#team1 + 1] = spawn end
    end
    local team2 = {}
    for _, item in ipairs(lists.team2Spawns or {}) do
        local spawn = roundSpawn(item)
        if spawn then team2[#team2 + 1] = spawn end
    end

    local ballSpawn = roundSpawn((lists.ballSpawn or {})[1])
    local goals = {}
    for team = 1, 2 do
        local goal = roundSpawn((lists["goal" .. team] or {})[1])
        local size = M.goalSizes[team] or defaultGoalSize()
        if goal then
            goals[team] = {
                pos = goal.pos,
                dir = goal.dir,
                width = size.width,
                height = size.height,
                depth = size.depth,
            }
        end
    end

    local payload = {
        id = M.id,
        createNew = M.id == nil,
        name = M.name,
        enabled = M.enabled,
        ballModel = M.ballModel,
        ballConfig = M.ballConfig,
        vehiclePresetId = M.vehiclePresetId,
        ballSpawn = ballSpawn,
        teamSpawns = { team1, team2 },
        goals = goals,
        bounds = M.bounds,
        props = M.props or {},
        defaults = M.defaults,
    }
    beamjoy_communications.send("footballArenaSave", payload)
    beamjoy_communications.addOneUseHandler("footballArenaSaved", function(status, result)
        if status then
            M.id = tonumber(result) or M.id or
                (beamjoy_football.data and tonumber(beamjoy_football.data.id))
            if M.id then beamjoy_football.selectEditorArena(M.id) end
            -- Keep the just-saved editor state (including current point selection) while publishing
            -- its assigned ID to Angular. The cache refresh may have arrived before this ack and was
            -- intentionally ignored while the draft was dirty.
            pushMeta()
            listEditor.clearDirty()
        else
            -- Keep the unsaved edits on validation/permission errors so the arena can be corrected.
            toast.error(type(result) == "string" and result or "Failed to save data")
        end
    end, 5000)
end

local function onDelete()
    if not parent or listEditor.isDirty() or not M.id then return end
    beamjoy_communications.send("footballArenaDelete", M.id)
    beamjoy_communications.addOneUseHandler("footballArenaDeleted", function(status, err)
        if status then
            refresh()
            listEditor.clearDirty()
        else
            toast.error(err or "Failed to delete data")
        end
    end, 5000)
end

---@param activityEditor BJActivityEditorCommon
local function onInit(activityEditor)
    parent = activityEditor
    listEditor.onInit()

    beamjoy_communications_ui.addHandler("BJEditorFootballArenaOpen", onOpen)
    beamjoy_communications_ui.addHandler("BJEditorFootballSelectSavedArena", onSelectArena)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaNew", onNewArena)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaClose", parent.onClose)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSetName", onSetName)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSetEnabled", onSetEnabled)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSetBallModel", onSetBallModel)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSetBallConfig", onSetBallConfig)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSetVehiclePreset", onSetVehiclePreset)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSetDefaults", onSetDefaults)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSetGoalSizes", onSetGoalSizes)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSetBounds", onSetBounds)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaCreateBounds", onCreateBounds)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaUseVehicle", onUseCurrentVehicle)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaSave", onSave)
    beamjoy_communications_ui.addHandler("BJEditorFootballArenaDelete", onDelete)
end

local function onClose()
    if not parent then return end
    if parent.activeEditor == M then
        listEditor.close()
    end
end

M.onInit = onInit
M.onClose = onClose
M.onBJClick = listEditor.onBJClick
M.onUpdate = onUpdate
M.onBJFootballArenaChanged = onArenaChanged

return M
