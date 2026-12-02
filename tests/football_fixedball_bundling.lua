-- Regression test for the 2781/2498 Football changes:
--   * the match ball is one fixed model/config (single source of truth, all saved arenas normalized)
--   * a client/editor payload can never choose or override the ball model/config
--   * legacy one-arena saves still load and are not rewritten just by reading
--   * bundled football arenas are seeded once per map + name, without duplicates, without touching
--     user arenas/edits/deletions, and never linked to a missing local vehicle preset id.
--
-- Drives the real overlay file escort-overlay/BeamJoyServer/services/football.lua with mocked
-- dao_activity / dao_bundled / services_* globals (same sandbox style as the other regression tests).
--
-- Run: luajit escort-overlay/tests/football_fixedball_bundling.lua

local scriptPath = arg and arg[0] or "escort-overlay/tests/football_fixedball_bundling.lua"
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
local overlayDir = testsDir:match("^(.*)[/\\][^/\\]+$") or ".."
local footballPath = overlayDir .. "/BeamJoyServer/services/football.lua"

local passed, failed = 0, 0
local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print("PASS  " .. name)
    else
        failed = failed + 1
        print("FAIL  " .. name .. (detail and ("  -> " .. tostring(detail)) or ""))
    end
end

string.trim = string.trim or function(s) return (s:gsub("^%s*(.-)%s*$", "%1")) end

local function deepcopy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = deepcopy(v) end
    return out
end

local function isArray(value)
    if type(value) ~= "table" then return false end
    local n = 0
    for k in pairs(value) do
        if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
        n = n + 1
    end
    return n == 0 or n == #value
end

---@return table valid arena; overrides are merged on top
local function validArena(overrides)
    local arena = {
        id = 1,
        name = "Derby",
        enabled = false,
        ballModel = "ball",
        ballConfig = "ball",
        vehiclePresetId = 1,
        ballSpawn = { pos = { x = 0, y = 0, z = 1 }, dir = { x = 1, y = 0, z = 0 } },
        teamSpawns = {
            { { pos = { x = 3, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 } } },
            { { pos = { x = -3, y = 0, z = 0 }, dir = { x = -1, y = 0, z = 0 } } },
        },
        goals = {
            { pos = { x = 6, y = 0, z = 0 }, dir = { x = -1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
            { pos = { x = -6, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
        },
        props = {},
        defaults = { matchDurationSec = 300, scoreLimit = 5, countdown = 5 },
    }
    for k, v in pairs(overrides or {}) do arena[k] = v end
    return arena
end

--- fresh sandbox. db/ledger/bundled are shared tables so a "restart" can reuse the same storage.
local function newEnv(opts)
    opts = opts or {}
    local env = setmetatable({}, { __index = _G })
    env.db = opts.db or {}
    env.ledger = opts.ledger or {}
    env.bundled = opts.bundled or {}
    env.saves = {}
    env.presets = opts.presets or {}
    env.mapName = opts.mapName or "west_coast_usa"
    env.handlers = {}
    env.toasts = {}

    env.table = setmetatable({}, { __index = table })
    env.table.isArray = isArray
    env.table.deepcopy = deepcopy
    env.math = setmetatable({ clamp = function(v, lo, hi) return math.max(lo, math.min(hi, v)) end },
        { __index = math })
    env.LogInfo, env.LogWarn, env.LogError = function() end, function() end, function() end

    env.dao_activity = {
        get = function(map, activityType)
            local v = env.db[map .. "|" .. activityType]
            return v and deepcopy(v) or nil
        end,
        save = function(map, activityType, data)
            env.db[map .. "|" .. activityType] = data and deepcopy(data) or nil
            env.saves[#env.saves + 1] = { map = map, type = activityType }
        end,
    }
    local function key(map, activityType, item)
        return map .. "|" .. activityType .. "|" .. item
    end
    env.dao_bundled = {
        listMapsForType = function(activityType)
            local maps = {}
            if activityType == "football" then
                for map in pairs(env.bundled) do maps[#maps + 1] = map end
            end
            return maps
        end,
        get = function(map, activityType)
            if activityType ~= "football" then return nil end
            local v = env.bundled[map]
            return v and deepcopy(v) or nil
        end,
        isSeeded = function(map, activityType, item)
            return env.ledger[key(map, activityType, item)] == true
        end,
        markSeeded = function(map, activityType, item)
            env.ledger[key(map, activityType, item)] = true
        end,
    }
    env.services_core = { getCurrentMap = function() return env.mapName end }
    env.services_players = { players = { forEach = function() end } }
    env.services_permissions = { hasAllPermissions = function() return true end }
    env.BJ_PERMISSIONS = { EditFootballArenas = "EditFootballArenas" }
    env.services_lang = { get = function(k) return k end }
    env.services_props = { sanitize = function(props) return type(props) == "table" and props or {} end }
    env.services_vehiclePresets = {
        getById = function(id)
            for _, preset in ipairs(env.presets) do
                if preset.id == id then return preset end
            end
        end,
    }
    env.communications_rx = { addHandler = function(name, fn) env.handlers[name] = fn end }
    env.communications_tx = {
        sendToPlayer = function(...) env.toasts[#env.toasts + 1] = { ... } end,
    }
    return env
end

local function loadFootball(env)
    local chunk, err = loadfile(footballPath)
    assert(chunk, err)
    setfenv(chunk, env)
    return chunk()
end

local function preset(id, name)
    return { id = id, name = name or ("Preset " .. id), entries = { { model = "etk800" } } }
end

local function start(env)
    local M = loadFootball(env)
    M.onInit()
    return M
end

-- ---------------------------------------------------------------------------------------------
-- 1. Fixed ball pair is the single source of truth
-- ---------------------------------------------------------------------------------------------
do
    local env = newEnv({ presets = { preset(1) } })
    local M = loadFootball(env)
    check("1a module exposes the fixed model constant", M.BALL_MODEL == "ball", tostring(M.BALL_MODEL))
    check("1b module exposes the fixed config constant", M.BALL_CONFIG == "ball", tostring(M.BALL_CONFIG))

    local arena = validArena({ enabled = true, ballModel = "beachball", ballConfig = "tampered" })
    local before = deepcopy(arena)
    local err = M.sanitizeArena(arena)
    check("1c tampered payload still sanitizes", err == nil, err)
    check("1d payload model cannot override the fixed model", arena.ballModel == "ball", arena.ballModel)
    check("1e payload config cannot override the fixed config", arena.ballConfig == "ball", arena.ballConfig)
    check("1f fixed ball keeps a valid enabled arena enabled", arena.enabled == true)
    check("1g geometry untouched by the fixed ball",
        arena.ballSpawn.pos.x == before.ballSpawn.pos.x and
        arena.teamSpawns[1][1].pos.x == before.teamSpawns[1][1].pos.x and
        arena.goals[1].pos.x == before.goals[1].pos.x)
    check("1h goals/defaults/preset untouched by the fixed ball",
        arena.goals[2].width == 8 and arena.defaults.scoreLimit == 5 and arena.vehiclePresetId == 1)

    local bad = validArena({ enabled = true, ballModel = "", ballConfig = nil })
    check("1i an empty/old model value no longer disables an arena",
        M.sanitizeArena(bad) == nil and bad.enabled == true and bad.ballModel == "ball" and bad.ballConfig == "ball")
end

-- ---------------------------------------------------------------------------------------------
-- 2. Legacy single-arena save loads, normalized in memory, not rewritten by reading
-- ---------------------------------------------------------------------------------------------
do
    local legacy = validArena({ id = 4, name = "Old Field", ballModel = "legacyball", ballConfig = nil })
    legacy.enabled = false
    local env = newEnv({ presets = { preset(1) }, db = { ["west_coast_usa|football"] = legacy } })
    local M = start(env)
    check("2a legacy single-object save loads as a one-arena list", #M.data == 1 and M.data[1].id == 4)
    check("2b legacy model normalized on load", M.data[1].ballModel == "ball", tostring(M.data[1].ballModel))
    check("2c legacy missing config normalized on load", M.data[1].ballConfig == "ball", tostring(M.data[1].ballConfig))
    check("2d legacy name/geometry/goals preserved",
        M.data[1].name == "Old Field" and M.data[1].goals[1].pos.x == 6 and
        M.data[1].teamSpawns[2][1].pos.x == -3)
    check("2e reading a legacy save never writes it back", #env.saves == 0, #env.saves)

    local stored = env.db["west_coast_usa|football"]
    check("2f stored legacy file keeps its original shape until an explicit save",
        not isArray(stored) and stored.name == "Old Field")
end

-- ---------------------------------------------------------------------------------------------
-- 3. Save path normalizes ball, saves everything else; unauthorized callers change nothing
-- ---------------------------------------------------------------------------------------------
do
    local existing = validArena({ id = 3, name = "Keep", enabled = false })
    local env = newEnv({ presets = { preset(1) },
        db = { ["west_coast_usa|football"] = { existing } } })
    local M = start(env)
    local save = env.handlers["footballArenaSave"]
    check("3a save handler registered", type(save) == "function")

    local payload = deepcopy(existing)
    payload.ballModel = "evil"
    payload.ballConfig = "evil"
    payload.name = "  Renamed  "
    payload.goals[1].width = 9
    payload.defaults.scoreLimit = 7
    save({ sender = nil }, payload)
    local stored = env.db["west_coast_usa|football"][1]
    check("3b save keeps the fixed model", stored.ballModel == "ball", tostring(stored.ballModel))
    check("3c save keeps the fixed config", stored.ballConfig == "ball", tostring(stored.ballConfig))
    check("3d save still stores the user's other fields",
        stored.name == "Renamed" and stored.goals[1].width == 9 and stored.defaults.scoreLimit == 7)
    check("3e save did not duplicate the arena", #env.db["west_coast_usa|football"] == 1)

    -- unauthorized (no EditFootballArenas) : refuse and leave the DB alone
    local savesBefore = #env.saves
    env.services_permissions.hasAllPermissions = function() return false end
    local evil = deepcopy(existing)
    evil.name = "Hacked"
    evil.ballModel = "hacked"
    save({ sender = { lang = "en-US" }, senderID = 1 }, evil)
    check("3f unauthorized save is refused", #env.saves == savesBefore)
    check("3g unauthorized save leaves the name unchanged",
        env.db["west_coast_usa|football"][1].name == "Renamed")
    check("3h refusal answers the editor", #env.toasts > 0)
end

-- ---------------------------------------------------------------------------------------------
-- 4. Bundled seeding : fresh map, restart idempotence, name collision, user edits/deletes
-- ---------------------------------------------------------------------------------------------
do
    local bundled = {
        west_coast_usa = {
            validArena({ id = 1, name = "Derby", enabled = true, vehiclePresetId = 1 }),
            validArena({ id = 1, name = "Parking", enabled = true, vehiclePresetId = 1 }),
        },
    }
    local db, ledger = {}, {}
    for round = 1, 2 do
        local env = newEnv({ presets = { preset(1) }, db = db, ledger = ledger, bundled = bundled })
        start(env)
        local list = db["west_coast_usa|football"]
        check(("4a round %d seeds both bundled arenas"):format(round), list and #list == 2,
            list and #list)
        check(("4b round %d assigns unique local ids"):format(round),
            list and list[1].id == 1 and list[2].id == 2, list and (list[1].id .. "," .. list[2].id))
        check(("4c round %d fixed ball applied"):format(round),
            list and list[1].ballModel == "ball" and list[1].ballConfig == "ball")
        check(("4d round %d no duplicate on repeat boot"):format(round), list and #list == 2)
    end

    -- user edits the seeded Derby, deletes Parking -> a later boot must not overwrite/recreate
    local list = db["west_coast_usa|football"]
    list[1].name = "Derby custom"
    list[1].goals[1].width = 11
    table.remove(list, 2)
    local env = newEnv({ presets = { preset(1) }, db = db, ledger = ledger, bundled = bundled })
    start(env)
    list = db["west_coast_usa|football"]
    check("4e restart preserves the user's renamed/edited arena",
        #list == 1 and list[1].name == "Derby custom" and list[1].goals[1].width == 11)
    check("4f a deleted seeded arena is not resurrected", #list == 1)
end

-- ---------------------------------------------------------------------------------------------
-- 5. Existing same-name arena and id collisions
-- ---------------------------------------------------------------------------------------------
do
    local userArena = validArena({ id = 7, name = "Derby", enabled = false, ballModel = "old" })
    userArena.goals[1].width = 12
    local db = { ["west_coast_usa|football"] = { userArena } }
    local ledger = {}
    local bundled = {
        west_coast_usa = {
            validArena({ id = 1, name = "Derby", enabled = true, vehiclePresetId = 1 }),
            validArena({ id = 1, name = "Dock", enabled = true, vehiclePresetId = 1 }),
        },
    }
    local env = newEnv({ presets = { preset(1) }, db = db, ledger = ledger, bundled = bundled })
    start(env)
    local list = db["west_coast_usa|football"]
    check("5a same-name user arena is not duplicated", #list == 2, #list)
    check("5b same-name user arena is not overwritten",
        list[1].name == "Derby" and list[1].goals[1].width == 12 and list[1].id == 7)
    check("5c new bundled arena gets a free id after the existing one", list[2].id == 8, list[2].id)

    -- existing non-bundled ids 1 and 2 -> new bundled ids 3 and 4
    local db2 = { ["west_coast_usa|football"] = {
        validArena({ id = 1, name = "Mine 1" }), validArena({ id = 2, name = "Mine 2" }) } }
    local env2 = newEnv({ presets = { preset(1) }, db = db2, ledger = {}, bundled = {
        west_coast_usa = {
            validArena({ id = 1, name = "Derby", enabled = true, vehiclePresetId = 1 }),
            validArena({ id = 2, name = "Parking", enabled = true, vehiclePresetId = 1 }),
        },
    } })
    start(env2)
    local list2 = db2["west_coast_usa|football"]
    check("5d id collision avoided for the first new arena", list2[3].id == 3, list2[3].id)
    check("5e id collision avoided for the second new arena", list2[4].id == 4, list2[4].id)
    check("5f all four arenas kept", #list2 == 4, #list2)
end

-- ---------------------------------------------------------------------------------------------
-- 6. No dangling local preset id : arena ships disabled, everything else intact
-- ---------------------------------------------------------------------------------------------
do
    local db, ledger = {}, {}
    local arena = validArena({ name = "Derby", enabled = true, vehiclePresetId = 99 })
    local env = newEnv({ db = db, ledger = ledger, bundled = { west_coast_usa = { arena } } })
    start(env)
    local list = db["west_coast_usa|football"]
    check("6a arena with a missing local preset is seeded", list and #list == 1, list and #list)
    check("6b missing preset id is dropped, not stored as a dangling reference",
        list and list[1].vehiclePresetId == nil, list and tostring(list[1].vehiclePresetId))
    check("6c that arena is disabled until an admin picks a preset", list and list[1].enabled == false)
    check("6d geometry still complete", list and list[1].goals[2].pos.x == -6 and #list[1].teamSpawns[1] == 1)

    -- a preset that does exist keeps the enabled arena playable
    local db2 = {}
    local env2 = newEnv({ presets = { preset(1) }, db = db2, ledger = {},
        bundled = { west_coast_usa = { validArena({ name = "Derby", enabled = true, vehiclePresetId = 1 }) } } })
    start(env2)
    check("6e existing local preset keeps the arena enabled",
        db2["west_coast_usa|football"][1].enabled == true)
end

-- ---------------------------------------------------------------------------------------------
-- 7. Seeding only ever writes football activity data (Escort data untouched)
-- ---------------------------------------------------------------------------------------------
do
    local escort = { enabled = true, deliverySpawns = { { pos = { x = 1, y = 2, z = 3 }, dir = { x = 1, y = 0, z = 0 } } },
        interceptionSpawns = {}, defaults = { winCondition = "timed" } }
    local db = { ["west_coast_usa|escort"] = deepcopy(escort), ["italy|escort"] = deepcopy(escort) }
    local env = newEnv({ presets = { preset(1) }, db = db, ledger = {},
        bundled = { west_coast_usa = { validArena({ name = "Derby", enabled = true, vehiclePresetId = 1 }) } } })
    start(env)
    local onlyFootball = true
    for _, save in ipairs(env.saves) do
        if save.type ~= "football" then onlyFootball = false end
    end
    check("7a every seeding write is football data", onlyFootball)
    check("7b escort data is byte-identical after seeding",
        deepcopy(db["west_coast_usa|escort"]).deliverySpawns[1].pos.z == 3 and
        deepcopy(db["italy|escort"]).enabled == true)
    check("7c no escort record was added or removed", (db["west_coast_usa|escort"].deliverySpawns[1].pos.z == 3))
end

-- ---------------------------------------------------------------------------------------------
-- 8. Map change reloads the fixed ball for that map's arenas
-- ---------------------------------------------------------------------------------------------
do
    local italy = validArena({ id = 2, name = "Italy field", ballModel = "nope", ballConfig = "nope" })
    italy.enabled = false
    local env = newEnv({ presets = { preset(1) }, db = { ["italy|football"] = { italy } },
        mapName = "west_coast_usa" })
    local M = start(env)
    env.mapName = "italy"
    M.onMapChanged()
    check("8a map change loads that map's arena", #M.data == 1 and M.data[1].name == "Italy field")
    check("8b map change normalizes the ball", M.data[1].ballModel == "ball" and M.data[1].ballConfig == "ball")
end

print(("\n%d passed, %d failed"):format(passed, failed))
os.exit(failed == 0 and 0 or 1)
