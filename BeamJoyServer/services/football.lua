--- Football arena definitions (multiple per map). Live matches belong to services/footballGrid.lua.
--- Arena props are static BeamJoy props; the live ball is a BeamMP-synchronized PROP vehicle.

---@class BJFootballPoint
---@field x number
---@field y number
---@field z number

---@class BJFootballGoal
---@field pos BJFootballPoint centre of the goal plane
---@field dir BJFootballPoint unit forward direction out of the defended goal
---@field width number opening width in metres
---@field height number opening height in metres
---@field depth number rendered net depth in metres

---@class BJFootballArena
---@field id integer stable arena id on the current map
---@field name string
---@field enabled boolean
---@field ballModel string BeamNG PROP model key
---@field ballConfig string? optional BeamNG PROP config key
---@field vehicleModel string? fallback player vehicle model used when a participant has no active car
---@field vehicleConfig string? optional BeamNG vehicle config key
---@field ballSpawn {pos:BJFootballPoint,dir:BJFootballPoint}
---@field teamSpawns table[] spawn points, indexed by team 1 and 2
---@field goals table[] goal planes, indexed by team 1 and 2
---@field props table[] static BeamJoy arena props
---@field defaults table match defaults
---@field bounds table? oriented rectangular OOB volume {center,width,length,height,yaw}; absent disables OOB

local M = {
    dependencies = { "dao_activity", "dao_bundled", "services_core", "services_props",
        "services_players", "services_permissions", "services_lang", "services_vehiclePresets" },
    ACTIVITY_TYPE = "football",
    NAME_MAX = 40,
    MAX_SPAWNS_PER_TEAM = 32,
    --- The one real match ball, verified against the installed game content
    --- (content/vehicles/ball.zip -> vehicles/ball/ball.jbeam + ball.pc) and the arenas already
    --- played on the target server. Kept here as the single source of truth: an arena's saved or
    --- payload-supplied model/config never overrides it, and old records are normalized to it on
    --- load/save without touching their geometry, goals or match defaults.
    BALL_MODEL = "ball",
    BALL_CONFIG = "ball",
    ---@type BJFootballArena[] arenas saved for the current map
    data = {},
}

local function point(v)
    if type(v) ~= "table" then return nil end
    local x, y, z = tonumber(v.x), tonumber(v.y), tonumber(v.z)
    if not x or not y or not z or x ~= x or y ~= y or z ~= z or
        math.abs(x) > 1e6 or math.abs(y) > 1e6 or math.abs(z) > 1e6 then return nil end
    return { x = x, y = y, z = z }
end

local function direction(v)
    local p = point(v)
    if not p then return nil end
    local length = math.sqrt(p.x * p.x + p.y * p.y + p.z * p.z)
    if length < 1e-5 then return nil end
    return { x = p.x / length, y = p.y / length, z = p.z / length }
end

local function sanitizeDefaults(raw)
    raw = type(raw) == "table" and raw or {}
    return {
        matchDurationSec = math.clamp(math.floor(tonumber(raw.matchDurationSec) or 300), 60, 3600),
        scoreLimit = math.clamp(math.floor(tonumber(raw.scoreLimit) or 5), 1, 99),
        countdown = math.clamp(math.floor(tonumber(raw.countdown) or 5), 3, 60),
        goalResetDelaySec = math.clamp(tonumber(raw.goalResetDelaySec) or 2, 0, 30),
        kickoffFreezeSec = math.clamp(tonumber(raw.kickoffFreezeSec) or 2, 0, 15),
        respawnFreezeSec = math.clamp(math.floor(tonumber(raw.respawnFreezeSec) or 2), 0, 15),
        touchCooldownMs = math.clamp(math.floor(tonumber(raw.touchCooldownMs) or 250), 50, 2000),
        goalDebounceSec = math.clamp(tonumber(raw.goalDebounceSec) or 2, 0.5, 10),
        allowJoinInProgress = raw.allowJoinInProgress == true,
        goalCollision = raw.goalCollision == true,
        gridReadyTimeout = math.clamp(tonumber(raw.gridReadyTimeout) or 15, 0, 120),
        gridTimeout = math.clamp(tonumber(raw.gridTimeout) or 120, 10, 600),
    }
end

local function sanitizeSpawnList(raw)
    local out = {}
    if type(raw) ~= "table" then return out end
    for _, item in ipairs(raw) do
        if #out >= M.MAX_SPAWNS_PER_TEAM then break end
        local pos, dir = type(item) == "table" and point(item.pos), type(item) == "table" and direction(item.dir)
        if pos and dir then out[#out + 1] = { pos = pos, dir = dir } end
    end
    return out
end

local function sanitizeGoal(raw)
    if type(raw) ~= "table" then return nil end
    local pos, dir = point(raw.pos), direction(raw.dir)
    local width, height, depth = tonumber(raw.width), tonumber(raw.height), tonumber(raw.depth)
    if not pos or not dir or not width or not height or not depth then return nil end
    return {
        pos = pos,
        dir = dir,
        width = math.clamp(width, 1, 100),
        height = math.clamp(height, 1, 50),
        depth = math.clamp(depth, 0.5, 30),
    }
end

-- Reject malformed optional geometry instead of silently replacing an existing arena's bounds.
local function sanitizeBounds(raw)
    if raw == nil then return nil end
    if type(raw) ~= "table" then return nil, "Invalid football arena boundary" end
    local center = point(raw.center)
    local width, length, height, yaw = tonumber(raw.width), tonumber(raw.length),
        tonumber(raw.height), tonumber(raw.yaw)
    local function finite(n)
        return n and n == n and n ~= math.huge and n ~= -math.huge
    end
    if not center or not finite(width) or not finite(length) or not finite(height) or
        not finite(yaw) or width < 2 or width > 2000 or length < 2 or length > 2000 or
        height < 2 or height > 500 or math.abs(yaw) > 36000 then
        return nil, "Invalid football arena boundary (centre, width/length 2-2000 m, height 2-500 m, yaw)"
    end
    return { center = center, width = width, length = length, height = height,
        yaw = yaw % 360 }
end

local function insideBounds(bounds, pos, margin)
    local angle = math.rad(bounds.yaw)
    local dx, dy = pos.x - bounds.center.x, pos.y - bounds.center.y
    local x, y = dx * math.cos(angle) + dy * math.sin(angle),
        -dx * math.sin(angle) + dy * math.cos(angle)
    margin = margin or 0
    return math.abs(x) <= bounds.width / 2 - margin and
        math.abs(y) <= bounds.length / 2 - margin and
        pos.z >= bounds.center.z + margin and
        pos.z <= bounds.center.z + bounds.height - margin
end

---@param arena any
---@return string? error
local function sanitizeArena(arena)
    if type(arena) ~= "table" then return "Invalid arena data" end
    arena.name = type(arena.name) == "string" and arena.name:trim() or ""
    if #arena.name > M.NAME_MAX then arena.name = arena.name:sub(1, M.NAME_MAX) end
    if #arena.name == 0 then return "The arena needs a name" end

    local id = tonumber(arena.id)
    arena.id = id and id >= 1 and math.floor(id) or nil

    arena.enabled = arena.enabled == true
    -- Fixed match ball : the model/config are not an arena setting any more. Any value sent by an
    -- editor (old client, stale cache, tampered payload) is ignored here, server-side.
    arena.ballModel = M.BALL_MODEL
    arena.ballConfig = M.BALL_CONFIG
    local presetId = tonumber(arena.vehiclePresetId)
    arena.vehiclePresetId = presetId and presetId > 0 and math.floor(presetId) or nil
    local vehiclePreset = arena.vehiclePresetId and
        services_vehiclePresets.getById(arena.vehiclePresetId) or nil

    local ballPos = type(arena.ballSpawn) == "table" and point(arena.ballSpawn.pos)
    local ballDir = type(arena.ballSpawn) == "table" and direction(arena.ballSpawn.dir)
    arena.ballSpawn = ballPos and ballDir and { pos = ballPos, dir = ballDir } or nil
    arena.teamSpawns = {
        sanitizeSpawnList(type(arena.teamSpawns) == "table" and arena.teamSpawns[1]),
        sanitizeSpawnList(type(arena.teamSpawns) == "table" and arena.teamSpawns[2]),
    }
    arena.goals = {
        sanitizeGoal(type(arena.goals) == "table" and arena.goals[1]),
        sanitizeGoal(type(arena.goals) == "table" and arena.goals[2]),
    }

    local bounds, boundsErr = sanitizeBounds(arena.bounds)
    if boundsErr then return boundsErr end
    arena.bounds = bounds
    if bounds and arena.ballSpawn then
        if not insideBounds(bounds, arena.ballSpawn.pos, 0.5) then
            return "The football ball spawn must be inside the boundary with room for the ball"
        end
    end
    if bounds then
        for team = 1, 2 do
            for _, spawn in ipairs(arena.teamSpawns[team]) do
                if not insideBounds(bounds, spawn.pos) then
                    return "Team spawns must be inside the football boundary"
                end
            end
            local goal = arena.goals[team]
            if goal then
                if not insideBounds(bounds, goal.pos) then
                    return "Goal frames and nets must be inside the football boundary"
                end
                local dx, dy = goal.dir.x, goal.dir.y
                local norm = math.sqrt(dx * dx + dy * dy)
                if norm < 1e-5 then return "Goal direction must be horizontal inside the boundary" end
                dx, dy = dx / norm, dy / norm
                for _, depth in ipairs({ 0, goal.depth }) do
                    for _, side in ipairs({ -1, 1 }) do
                        local pos = { x = goal.pos.x - dx * depth - dy * side * goal.width / 2,
                            y = goal.pos.y - dy * depth + dx * side * goal.width / 2,
                            z = goal.pos.z + goal.height }
                        if not insideBounds(bounds, pos) then
                            return "Goal frames and nets must be inside the football boundary"
                        end
                    end
                end
            end
        end
    end

    local props, propsErr = services_props.sanitize(arena.props, "A football arena")
    if not props then return propsErr end
    arena.props = props
    arena.defaults = sanitizeDefaults(arena.defaults)

    if arena.enabled then
        if #arena.teamSpawns[1] < 1 or #arena.teamSpawns[2] < 1 then
            return "An enabled arena needs at least one spawn for each team"
        end
        if not arena.ballModel or arena.ballModel == "" or not arena.ballSpawn then
            return "An enabled arena needs a ball model and a ball spawn point"
        end
        if not arena.goals[1] or not arena.goals[2] then
            return "An enabled arena needs both goal triggers"
        end
        if not vehiclePreset or type(vehiclePreset.entries) ~= "table" or #vehiclePreset.entries == 0 then
            return "An enabled arena needs a vehicle preset with at least one vehicle"
        end
    end
    return nil
end

local function pushCacheToAll()
    services_players.players:forEach(function(player)
        local caches = {}
        M.onBJRequestCache(caches)
        communications_tx.sendToPlayer(player.playerID, "sendCache", caches)
    end)
end

--- Saved football data is a list of arenas; the original format persisted one arena object. Read
--- both shapes without writing anything back merely by reading (same rule the editor already
--- follows: a legacy object only becomes an array on an explicit save/seed).
---@param saved any
---@return table[]
local function savedArenaList(saved)
    if type(saved) ~= "table" then return {} end
    if not table.isArray(saved) then return next(saved) and { saved } or {} end
    return saved
end

---@param list table[]
---@return integer
local function nextArenaId(list)
    local id = 0
    for _, arena in ipairs(list) do
        id = math.max(id, math.floor(tonumber(arena and arena.id) or 0))
    end
    return id + 1
end

local function loadData()
    local saved = dao_activity.get(services_core.getCurrentMap(), M.ACTIVITY_TYPE)
    -- Backward compatibility: Football used to persist one arena object. Normalize it in memory to
    -- the same list shape races use, and only write the new shape on an explicit editor save/seed.
    M.data = savedArenaList(saved)
    local validArenas = {}
    for _, arena in ipairs(M.data) do
        if type(arena) == "table" then validArenas[#validArenas + 1] = arena end
    end
    M.data = validArenas
    local usedIds, nextId = {}, 1
    for _, arena in ipairs(M.data) do
        if type(arena) == "table" then
            local id = tonumber(arena.id)
            if not id or id < 1 or id ~= math.floor(id) or usedIds[id] then
                while usedIds[nextId] do nextId = nextId + 1 end
                id = nextId
            end
            arena.id = id
            usedIds[id] = true
            nextId = math.max(nextId, id + 1)
            -- Saved invalid geometry must not be rewritten merely by reading the map.
            if sanitizeArena(arena) then arena.enabled = false end
        end
    end
    pushCacheToAll()
end

local function saveData()
    dao_activity.save(services_core.getCurrentMap(), M.ACTIVITY_TYPE, M.data)
end

--- Auto-imports the mod's own bundled arenas (`bundledContent/activities/<map>_football.json`),
--- mirroring services/derby.lua's seedBundledArenas and the shared dao_bundled ledger:
---   * one entry is considered at most once per map + name, ever : a later restart, a renamed or a
---     deleted copy is never silently re-created (same policy as Race/Hunter/Derby content);
---   * an existing arena with the same name is left untouched and simply marked as handled, so a
---     user's own arena (or edits of a previously seeded one) is never overwritten;
---   * a fresh arena gets the next free numeric id on that map, never a colliding one;
---   * bundled arenas carry no portable vehicle-preset reference : when the local server has no
---     preset with that id, the id is dropped and the arena is shipped disabled rather than linked
---     to a preset id that does not exist here. An admin only has to pick a preset and enable it.
--- Only football data is read/written here.
local function seedBundledArenas()
    for _, mapName in ipairs(dao_bundled.listMapsForType(M.ACTIVITY_TYPE)) do
        local bundled = dao_bundled.get(mapName, M.ACTIVITY_TYPE)
        if table.isArray(bundled) then
            local live = savedArenaList(dao_activity.get(mapName, M.ACTIVITY_TYPE))
            local changed = false
            for _, raw in ipairs(bundled) do
                local name = type(raw) == "table" and raw.name
                if type(name) == "string" and #name > 0 and
                    not dao_bundled.isSeeded(mapName, M.ACTIVITY_TYPE, name) then
                    local exists = false
                    for _, arena in ipairs(live) do
                        if type(arena) == "table" and arena.name == name then exists = true; break end
                    end
                    if not exists then
                        local candidate = table.deepcopy(raw)
                        local presetId = tonumber(candidate.vehiclePresetId)
                        if presetId and not services_vehiclePresets.getById(presetId) then
                            candidate.vehiclePresetId = nil
                            if candidate.enabled then
                                candidate.enabled = false
                                LogInfo(string.format(
                                    "seedBundledFootballArenas: %s / %s disabled, bundled preset %d is not installed here",
                                    mapName, name, presetId))
                            end
                        end
                        local err = sanitizeArena(candidate)
                        if err then
                            LogError(string.format(
                                "seedBundledFootballArenas: %s / %s failed sanitation: %s",
                                mapName, name, err))
                        else
                            candidate.id = nextArenaId(live)
                            table.insert(live, candidate)
                            changed = true
                            LogInfo(string.format(
                                "seedBundledFootballArenas: seeded %s / %s", mapName, name))
                        end
                    end
                    dao_bundled.markSeeded(mapName, M.ACTIVITY_TYPE, name)
                end
            end
            if changed then dao_activity.save(mapName, M.ACTIVITY_TYPE, live) end
        end
    end
end

local function onBJRequestCache(caches)
    caches.footballArenas = M.data
    -- Keep the former single-arena cache key for clients that have not yet updated.
    caches.footballArena = M.data[1]
end

local function canEdit(ctxt)
    return not ctxt.sender or services_permissions.hasAllPermissions(ctxt.senderID,
        BJ_PERMISSIONS.EditFootballArenas)
end

local function refuse(ctxt, event, message)
    if ctxt.sender then
        communications_tx.sendToPlayer(ctxt.senderID, "toast", "error", message)
        communications_tx.sendToPlayer(ctxt.senderID, event, false, message)
    end
end

local function footballArenaSave(ctxt, arena)
    if not canEdit(ctxt) then
        local message = ctxt.sender and services_lang.get("error.insufficientPermissions", ctxt.sender.lang)
        return refuse(ctxt, "footballArenaSaved", message or "Not allowed")
    end
    if type(arena) ~= "table" then return refuse(ctxt, "footballArenaSaved", "Invalid arena data") end

    local requestedId = tonumber(arena.id)
    local targetIndex
    if requestedId then
        for i, existing in ipairs(M.data) do
            if existing.id == requestedId then targetIndex = i; break end
        end
        if not targetIndex then
            return refuse(ctxt, "footballArenaSaved", "This football arena no longer exists")
        end
    elseif arena.createNew ~= true then
        -- Old clients sent no id. Preserve their one-arena save behavior, but never let an
        -- ambiguous legacy save overwrite one of several newly-created arenas.
        if #M.data == 1 then
            targetIndex = 1
            requestedId = M.data[1].id
        elseif #M.data > 1 then
            return refuse(ctxt, "footballArenaSaved", "Select an arena before saving")
        end
    end

    if requestedId then arena.id = requestedId else
        local nextId = 1
        for _, existing in ipairs(M.data) do
            nextId = math.max(nextId, (tonumber(existing.id) or 0) + 1)
        end
        arena.id = nextId
    end
    arena.createNew = nil
    local err = sanitizeArena(arena)
    if err then return refuse(ctxt, "footballArenaSaved", err) end
    if targetIndex then M.data[targetIndex] = arena else M.data[#M.data + 1] = arena end
    saveData()
    pushCacheToAll()
    if services_footballGrid and type(services_footballGrid.pushSessionsList) == "function" then
        services_footballGrid.pushSessionsList()
    end
    if services_avalancheGrid and type(services_avalancheGrid.refreshLobbies) == "function" then
        services_avalancheGrid.refreshLobbies()
    end
    if ctxt.sender then communications_tx.sendToPlayer(ctxt.senderID, "footballArenaSaved", true, arena.id) end
end

local function footballArenaDelete(ctxt, arenaId)
    if not canEdit(ctxt) then
        local message = ctxt.sender and services_lang.get("error.insufficientPermissions", ctxt.sender.lang)
        return refuse(ctxt, "footballArenaDeleted", message or "Not allowed")
    end
    local targetId = tonumber(arenaId)
    if not targetId and #M.data == 1 then targetId = M.data[1].id end
    local targetIndex
    for i, arena in ipairs(M.data) do
        if arena.id == targetId then targetIndex = i; break end
    end
    if not targetIndex then
        return refuse(ctxt, "footballArenaDeleted", "Select an existing football arena to delete")
    end
    table.remove(M.data, targetIndex)
    saveData()
    pushCacheToAll()
    if services_footballGrid and type(services_footballGrid.pushSessionsList) == "function" then
        services_footballGrid.pushSessionsList()
    end
    if services_avalancheGrid and type(services_avalancheGrid.refreshLobbies) == "function" then
        services_avalancheGrid.refreshLobbies()
    end
    if ctxt.sender then communications_tx.sendToPlayer(ctxt.senderID, "footballArenaDeleted", true, targetId) end
end

local function getArena(arenaId)
    if arenaId ~= nil then
        local wanted = tonumber(arenaId)
        for _, arena in ipairs(M.data) do
            if wanted and arena.id == wanted then return arena end
        end
        return nil
    end
    for _, arena in ipairs(M.data) do
        if arena.enabled then return arena end
    end
end

local function getArenas()
    return M.data
end

local function onInit()
    communications_rx.addHandler("footballArenaSave", footballArenaSave)
    communications_rx.addHandler("footballArenaDelete", footballArenaDelete)
    -- Same order as derby/hunter: seed bundled content first, then read the current map.
    seedBundledArenas()
    loadData()
end

M.onInit = onInit
M.onBJRequestCache = onBJRequestCache
M.onMapChanged = loadData
M.getArena = getArena
M.getArenas = getArenas
M.sanitizeArena = sanitizeArena
M.sanitizeDefaults = sanitizeDefaults
M.sanitizeBounds = sanitizeBounds
M.seedBundledArenas = seedBundledArenas

return M
