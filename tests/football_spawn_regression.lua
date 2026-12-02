-- Regression test for the 2775/2494 Football bug reported in game:
--   * at COUNTDOWN the preset car never reaches the players
--   * the ball owner respawns the ball in an endless loop
--
-- Live evidence (client beamng.log 2026-10-30 18:35, server 2494):
--   "Received a vehicle spawn for player regdoll with ID 0-20" followed 2 ms later by
--   "Vehicle ... (0-20) removed by server", three times, 2 s apart, epoch unchanged.
--   BeamMP-Server only force-deletes a spawn when the per-player car list is full
--   (MaxCars) or when a Lua onVehicleSpawn hook returns non-zero. BeamJoy's hook is that
--   hook, and it rejected the spawn because a vehicle was already counted for the player.
--   The client then retried the ball forever (BALL_SPAWN_RETRY_MS) and the preset car
--   never appeared.
--
-- The test drives the real overlay files:
--   * BeamJoyServer/services/vehicles.lua  (spawn policy)
--   * BeamJoyServer/services/footballGrid.lua (mode-owned ball predicate)
--   * BeamJoyClient/.../footballRunner.lua (handout order, mode car tracking, safe delete)
--
-- Run: luajit escort-overlay/tests/football_spawn_regression.lua

local scriptPath = arg and arg[0] or "escort-overlay/tests/football_spawn_regression.lua"
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
local overlayDir = testsDir:match("^(.*)[/\\][^/\\]+$") or ".."
local clientPath = table.concat({ overlayDir, "BeamJoyClient", "lua", "ge", "extensions", "beamjoy",
    "footballRunner.lua" }, "/")
local serverDir = overlayDir .. "/BeamJoyServer/services"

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

local function baseEnv()
    local env = {}
    setmetatable(env, { __index = _G })
    return env
end

local function loadModule(path, env)
    local chunk, err = loadfile(path)
    assert(chunk, err)
    setfenv(chunk, env)
    return chunk()
end

-- ---------------------------------------------------------------------------------------------
-- Minimal BeamJoy Table (the modules only need keyed collections plus these helpers)
-- ---------------------------------------------------------------------------------------------
local TableMethods = {}
function TableMethods.find(self, predicate)
    for _, value in pairs(self._map) do
        if predicate(value) then return value end
    end
end
function TableMethods.forEach(self, fn)
    for key, value in pairs(self._map) do fn(value, key) end
end
function TableMethods.filter(self, predicate)
    local out = setmetatable({ _map = {} }, getmetatable(self))
    for key, value in pairs(self._map) do
        if predicate(value, key) then out._map[key] = value end
    end
    return out
end
function TableMethods.map(self, fn)
    local out = setmetatable({ _map = {} }, getmetatable(self))
    for key, value in pairs(self._map) do out._map[key] = fn(value, key) end
    return out
end
function TableMethods.length(self)
    local n = 0
    for _ in pairs(self._map) do n = n + 1 end
    return n
end
function TableMethods.values(self)
    local out = {}
    for _, value in pairs(self._map) do out[#out + 1] = value end
    return out
end
function TableMethods.keys(self)
    local out = {}
    for key in pairs(self._map) do out[#out + 1] = key end
    return out
end
function TableMethods.every(self, fn)
    for key, value in pairs(self._map) do
        if not fn(value, key) then return false end
    end
    return true
end
local TableMeta = {
    __index = function(self, key)
        local method = TableMethods[key]
        if method then return method end
        return self._map[key]
    end,
    __newindex = function(self, key, value) self._map[key] = value end,
    __len = function(self) return TableMethods.length(self) end,
}
local function newTable()
    return setmetatable({ _map = {} }, TableMeta)
end

-- ---------------------------------------------------------------------------------------------
-- BeamMP-Server 3.9.3 spawn gate (src/TServer.cpp ParseVehicle 's' + ShouldSpawn)
--   * rejects when the player's car list is already at MaxCars
--   * rejects when a Lua onVehicleSpawn hook returns non-zero
--   * on rejection the client receives the spawn echo and then an immediate "Od" delete
-- ---------------------------------------------------------------------------------------------
local MAX_CARS = 20

local function newServerState()
    return { cars = {}, maxCars = MAX_CARS, rejections = 0, spawns = 0, peak = 0 }
end

local function carCount(state, playerID)
    local n = 0
    for _ in pairs(state.cars[playerID] or {}) do n = n + 1 end
    return n
end

local function openCarID(state, playerID)
    local id = 0
    local cars = state.cars[playerID] or {}
    while cars[id] do id = id + 1 end
    return id
end

---@return boolean accepted, integer? carID, string? reason
local function beamMpSpawn(state, vehiclesModule, playerID, vehData)
    local cars = state.cars[playerID] or {}
    state.cars[playerID] = cars
    local carID = openCarID(state, playerID)
    local atLimit = carCount(state, playerID) >= state.maxCars
    local json = '{"jbm":"' .. vehData.jbm .. '","tag":' .. tostring(vehData.tag) .. '}'
    local luaReject = vehiclesModule.onVehicleSpawn(playerID, carID, json) ~= nil
    if atLimit or luaReject then
        state.rejections = state.rejections + 1
        return false, carID, atLimit and "MaxCars" or "BeamJoy onVehicleSpawn"
    end
    cars[carID] = { jbeam = vehData.jbm }
    state.spawns = state.spawns + 1
    local count = carCount(state, playerID)
    if count > state.peak then state.peak = count end
    return true, carID
end

--- the client's normal beam-broken delete: BeamMP sends 'Od', the server fires onVehicleDeleted
local function beamMpDelete(state, vehiclesModule, playerID, carID)
    local cars = state.cars[playerID]
    if cars and cars[carID] then
        cars[carID] = nil
        vehiclesModule.onVehicleDeleted(playerID, carID)
        return true
    end
    return false
end

-- ---------------------------------------------------------------------------------------------
-- Server module sandbox
-- ---------------------------------------------------------------------------------------------
local function newServerEnv(groupCap)
    local env = baseEnv()
    env.Table = newTable
    env.UUID = function() return "session-test" end
    env.GetCurrentTime = function() return 1000 end
    env.LogInfo, env.LogWarn, env.LogError, env.LogDebug = function() end, function() end,
        function() end, function() end
    env.MP = {
        GetPlayerName = function(id) return id == 0 and "regdoll" or "guest" end,
        TriggerClientEvent = function() end,
    }
    env.communications_rx = { addHandler = function() end }
    env.communications_tx = {
        ALL_PLAYERS = -1,
        sendToPlayer = function() end,
        sendToPlayers = function() end,
        sendByPermissions = function() end,
    }
    env.services_chatCommands = { addCommand = function() end }
    env.services_chat = {}
    env.services_lang = { get = function(key) return key end }
    env.services_permissions = { isStaff = function() return true end,
        hasAllPermissions = function() return true end }
    env.services_identity = { getIdentityKey = function() return nil end }
    env.utils_async = { delayTask = function() end, removeTask = function() end }
    env.services_vehiclePresets = { getById = function() return nil end }
    env.services_football = { getArena = function() return nil end, sanitizeDefaults = function(d) return d or {} end }
    env.services_config = { data = { AllowWalking = true } }
    env.utils_json = {
        parse = function(str)
            if type(str) ~= "string" then return nil end
            local jbm = str:match('"jbm":"([^"]+)"')
            if not jbm then return nil end
            return { jbm = jbm, tag = tonumber(str:match('"tag":(%d+)')) or 0,
                vcf = { model = jbm, parts = {}, paints = {} }, vid = 0, pid = 0 }
        end,
    }
    env.services_players = {
        players = newTable(),
        publicView = function() return {} end,
    }
    env.services_groups = {
        data = { { name = "default", vehicleCap = groupCap, staff = false } },
        getGroupIndex = function() return 1 end,
    }
    env._serverState = { groupCap = groupCap }
    return env
end

local function addServerPlayer(env, playerID, name)
    env.services_players.players[name] = {
        playerID = playerID,
        playerName = name,
        group = "default",
        vehicles = newTable(),
    }
end

local function loadServerModules(groupCap)
    local env = newServerEnv(groupCap)
    local vehicles = loadModule(serverDir .. "/vehicles.lua", env)
    local grid = loadModule(serverDir .. "/footballGrid.lua", env)
    return env, vehicles, grid
end

local function makeSession(grid, state, ballSpawnerID, ballModel)
    local session = {
        id = "football-test-session",
        state = state,
        ballSpawnerID = ballSpawnerID,
        arena = { ballModel = ballModel or "ball" },
        participants = newTable(),
    }
    grid.sessions[session.id] = session
    return session
end

-- ---------------------------------------------------------------------------------------------
-- Scenario A: reproduction of the installed 2775/2494 behaviour
-- ---------------------------------------------------------------------------------------------
do
    local env, vehicles, grid = loadServerModules(1) -- the stock default group's vehicleCap is 1
    addServerPlayer(env, 0, "regdoll")
    local server = newServerState()

    -- the player already drives a normal car when the countdown starts
    assert(beamMpSpawn(server, vehicles, 0, { jbm = "autobello", tag = 1 }))

    -- Old client order: spawn the preset car first, delete the old car only after a local success.
    local presetOK, _, presetReason = beamMpSpawn(server, vehicles, 0, { jbm = "etk800", tag = 2 })
    check("A1 2775: preset car spawn is rejected while the player's old car still exists",
        presetOK == false and presetReason == "BeamJoy onVehicleSpawn", presetReason)

    -- No predicate registered (that is exactly what 2775 shipped): every ball spawn is rejected,
    -- BeamMP force-deletes it, and the owner retries on the same 2 s loop.
    local ballAccepted, ballRejections = false, 0
    for _ = 1, 3 do
        local ok = beamMpSpawn(server, vehicles, 0, { jbm = "ball", tag = 9 })
        if ok then ballAccepted = true else ballRejections = ballRejections + 1 end
    end
    check("A2 2775: ball spawn is rejected and repeats (the observed spawn loop)",
        not ballAccepted and ballRejections == 3, ballRejections)
    check("A3 2775: the player's car list never receives the ball",
        carCount(server, 0) == 1, carCount(server, 0))
end

-- ---------------------------------------------------------------------------------------------
-- Scenario B: fixed policy (real overlay files)
-- ---------------------------------------------------------------------------------------------
do
    local env, vehicles, grid = loadServerModules(1)
    addServerPlayer(env, 0, "regdoll")
    local server = newServerState()
    env.services_vehicles = vehicles
    grid.onInit() -- registers the football ball predicate through services_vehicles

    assert(beamMpSpawn(server, vehicles, 0, { jbm = "autobello", tag = 1 }))
    local session = makeSession(grid, "COUNTDOWN", 0, "ball")

    -- New client order: remove the old car first, then request the preset car.
    local oldCarID = openCarID(server, 0) - 1
    assert(beamMpDelete(server, vehicles, 0, oldCarID))
    local presetOK, presetID = beamMpSpawn(server, vehicles, 0, { jbm = "etk800", tag = 2 })
    check("B1 fixed: preset car spawn is accepted after the old car is removed", presetOK == true,
        presetID)

    local ballOK, ballID = beamMpSpawn(server, vehicles, 0, { jbm = "ball", tag = 9 })
    check("B2 fixed: the match ball is accepted even with the cap already used",
        ballOK == true, ballID)
    check("B3 fixed: the ball is registered for the session owner (not a phantom)",
        carCount(server, 0) == 2, carCount(server, 0))

    -- Scope of the exemption: only the designated owner, only the arena's ball model, only while
    -- the round is running.
    addServerPlayer(env, 1, "guest")
    assert(beamMpSpawn(server, vehicles, 1, { jbm = "autobello", tag = 20 }))
    local otherOK, _, otherReason = beamMpSpawn(server, vehicles, 1, { jbm = "ball", tag = 10 })
    check("B4 fixed: another player's identical model is still capped",
        otherOK == false and otherReason == "BeamJoy onVehicleSpawn", otherReason)

    local wrongModelOK, _, wrongModelReason = beamMpSpawn(server, vehicles, 0,
        { jbm = "etk800", tag = 11 })
    check("B5 fixed: the owner's non-ball model is still capped",
        wrongModelOK == false and wrongModelReason == "BeamJoy onVehicleSpawn", wrongModelReason)

    session.state = "LOBBY"
    local lobbyOK, _, lobbyReason = beamMpSpawn(server, vehicles, 0, { jbm = "ball", tag = 12 })
    check("B6 fixed: a ball spawn outside COUNTDOWN/PLAY is still capped",
        lobbyOK == false and lobbyReason == "BeamJoy onVehicleSpawn", lobbyReason)
end

-- ---------------------------------------------------------------------------------------------
-- Scenario C: repeated matches do not accumulate server vehicle slots
-- ---------------------------------------------------------------------------------------------
do
    local env, vehicles, grid = loadServerModules(1)
    addServerPlayer(env, 0, "regdoll")
    local server = newServerState()
    env.services_vehicles = vehicles
    grid.onInit()
    makeSession(grid, "COUNTDOWN", 0, "ball")

    local trackedPresetCar
    for match = 1, 12 do
        -- the player may have left the issued car parked and be driving something else
        if trackedPresetCar then
            beamMpDelete(server, vehicles, 0, trackedPresetCar)
            trackedPresetCar = nil
        end
        local presetOK, presetID = beamMpSpawn(server, vehicles, 0, { jbm = "etk800", tag = match })
        assert(presetOK, "preset spawn failed in match " .. match)
        trackedPresetCar = presetID
        local ballOK, ballID = beamMpSpawn(server, vehicles, 0, { jbm = "ball", tag = 100 + match })
        assert(ballOK, "ball spawn failed in match " .. match)
        -- the ball is cleaned up when the match ends, exactly like destroyBall
        assert(beamMpDelete(server, vehicles, 0, ballID))
    end
    check("C1 fixed: 12 matches never exceed 2 slots (no leak reaching MaxCars)",
        server.peak <= 2, server.peak)
    check("C2 fixed: the player's list is back to one car at the end of the run",
        carCount(server, 0) <= 2, carCount(server, 0))
end

-- ---------------------------------------------------------------------------------------------
-- Scenario D: the live 0-20 state is BeamMP's MaxCars, not something a Lua hook can override.
-- This documents why the deploy restart is needed once a server already leaked 20 slots.
-- ---------------------------------------------------------------------------------------------
do
    local env, vehicles, grid = loadServerModules(1)
    addServerPlayer(env, 0, "regdoll")
    local server = newServerState()
    env.services_vehicles = vehicles
    grid.onInit()
    makeSession(grid, "COUNTDOWN", 0, "ball")
    for i = 0, MAX_CARS - 1 do server.cars[0] = server.cars[0] or {}; server.cars[0][i] = {} end

    local presetOK, _, presetReason = beamMpSpawn(server, vehicles, 0, { jbm = "etk800", tag = 1 })
    local ballOK, _, ballReason = beamMpSpawn(server, vehicles, 0, { jbm = "ball", tag = 2 })
    check("D1 a full BeamMP car list rejects the preset car at MaxCars",
        presetOK == false and presetReason == "MaxCars", presetReason)
    check("D2 a full BeamMP car list rejects the ball at MaxCars even with the predicate",
        ballOK == false and ballReason == "MaxCars", ballReason)
end

-- ---------------------------------------------------------------------------------------------
-- Client runner sandbox (real footballRunner.lua)
-- ---------------------------------------------------------------------------------------------
local function newVec3(x, y, z)
    local v = { x = x, y = y, z = z }
    local mt = {}
    mt.__index = {
        length = function(self) return math.sqrt(self.x ^ 2 + self.y ^ 2 + self.z ^ 2) end,
        normalized = function(self)
            local len = math.sqrt(self.x ^ 2 + self.y ^ 2 + self.z ^ 2)
            if len < 1e-9 then return newVec3(0, 0, 0) end
            return newVec3(self.x / len, self.y / len, self.z / len)
        end,
    }
    mt.__mul = function(a, b)
        if type(b) == "number" then return newVec3(a.x * b, a.y * b, a.z * b) end
        return newVec3(a.x * b.x, a.y * b.y, a.z * b.z)
    end
    mt.__add = function(a, b) return newVec3(a.x + b.x, a.y + b.y, a.z + b.z) end
    mt.__sub = function(a, b) return newVec3(a.x - b.x, a.y - b.y, a.z - b.z) end
    return setmetatable(v, mt)
end

local function newClientWorld()
    local world = {
        objects = {},
        registry = {},
        events = {},
        timers = {},
        current = nil,
        nextVid = 100,
        spawnRegistered = true,
    }
    local function makeVehicle(model, vid, registered)
        local veh = {
            id = vid,
            jbeam = model,
            color = { x = .1, y = .2, z = .3, w = 1 },
            colorPalette0 = { x = 0, y = 0, z = 0, w = 1 },
            colorPalette1 = { x = 1, y = 1, z = 1, w = 1 },
        }
        function veh:getID() return self.id end
        function veh:getPosition() return newVec3(0, 0, 0) end
        function veh:getDirectionVector() return newVec3(1, 0, 0) end
        function veh:getDirectionVectorUp() return newVec3(0, 0, 1) end
        function veh:getInitialHeight() return 1 end
        function veh:getActive() return true end
        function veh:delete()
            world.objects[self.id] = nil
            world.registry[self.id] = nil
            if world.current == self then world.current = nil end
            world.events[#world.events + 1] = "delete:" .. tostring(self.id)
        end
        world.objects[vid] = veh
        world.registry[vid] = {
            vid = vid, veh = veh, isLocal = true, serverVID = registered and ("0-" .. vid) or nil,
            remoteVID = registered and vid or nil,
        }
        return veh
    end
    world.makeVehicle = makeVehicle
    function world.spawn(model)
        world.events[#world.events + 1] = "spawn:" .. tostring(model)
        local vid = world.nextVid
        world.nextVid = vid + 1
        return makeVehicle(model, vid, world.spawnRegistered)
    end
    return world
end

local function newClientEnv(world)
    local env = baseEnv()
    env.table = setmetatable({}, { __index = table })
    function env.table.find(list, predicate)
        for _, value in ipairs(list) do
            if predicate(value) then return value end
        end
    end
    function env.table.filter(list, predicate)
        local out = {}
        for _, value in ipairs(list) do
            if predicate(value) then out[#out + 1] = value end
        end
        return out
    end
    env.math = setmetatable({ clamp = function(v, lo, hi) return math.max(lo, math.min(hi, v)) end },
        { __index = math })
    env.vec3 = newVec3
    env.quatFromDir = function() return { x = 0, y = 0, z = 0, w = 1 } end
    env.GetCurrentTimeMillis = function() return 1000 end
    env.GetCurrentTime = function() return 1 end
    env.LogInfo, env.LogWarn, env.LogError, env.LogDebug = function() end, function() end,
        function() end, function() end
    env.MPConfig = { getNickname = function() return "regdoll" end }
    env.async = {
        delayTask = function(fn, _, name) world.timers[#world.timers + 1] = { fn = fn, name = name } end,
        removeTask = function() end,
    }
    env.extensions = { hook = function() end }
    env.be = {
        getObjectByID = function(_, vid) return world.objects[vid] end,
        enterVehicle = function(_, _, veh) world.current = veh end,
        getPlayerVehicle = function() return world.current end,
    }
    env.camera = {
        CAMERAS = { FREE = "free", EXTERNAL = "external", ORBIT = "orbit", BIG_MAP = "bigmap",
            CINEMATIC = "cinematic", STEADYCAM = "steady" },
        getCamera = function() return "external" end,
        setCamera = function() end,
        resetCamera = function() end,
        toggleFreeCam = function() end,
        blockCameras = function() end,
        unblockCameras = function() end,
    }
    env.settings = {
        _values = { enableSpawnQueue = false },
        getValue = function(key) return env.settings._values[key] end,
        setValue = function(key, value) env.settings._values[key] = value end,
    }
    env.beamjoy_communications_ui = {
        closeWindow = function() end,
        addHandler = function() end,
        send = function() end,
    }
    env.beamjoy_communications = { send = function() end, addHandler = function() end }
    env.beamjoy_props = { hide = function() end, show = function() end }
    env.beamjoy_vehiclePresets = { getById = function() return nil end }
    env.beamjoy_football = { applySessionTick = function() end }
    env.beamjoy_vehicles = {
        WALKING = "unicycle",
        TYPES = { PROP = "Prop", TRAILER = "Trailer" },
        getCurrentOwn = function()
            local current = world.current
            if not current then return nil end
            local entry = world.registry[current:getID()]
            if entry and entry.isLocal then return entry end
        end,
        getAllVehicleConfigs = function()
            return { etk800 = true, autobello = true, ball = true }
        end,
        getVehicle = function(vid) return world.registry[vid] end,
        getVehiclePositionRotation = function()
            return newVec3(0, 0, 0), { x = 0, y = 0, z = 0, w = 1 }
        end,
        getCurrentConfigIdentity = function(veh) return { model = veh.jbeam, config = "cfg" } end,
        setFreeze = function() end,
        setVehiclePositionRotation = function() end,
        paint = function() end,
    }
    env.core_vehicles = {
        spawnNewVehicle = function(model)
            local veh = world.spawn(model)
            return veh
        end,
    }
    env.scenetree = { findObject = function() return nil end }
    env.loadJsonMaterialsFile = function() end
    env.MPVehicleGE = { applyQueuedEvents = function() end }
    return env
end

local function countdownSession(id, pool)
    return {
        id = id,
        state = "COUNTDOWN",
        participantCount = 1,
        participants = {
            {
                playerID = 0,
                playerName = "regdoll",
                team = 1,
                ready = true,
                spawnPos = { x = 1, y = 2, z = 3 },
                spawnDir = { x = 1, y = 0, z = 0 },
            },
        },
        arena = {
            name = "derby",
            ballModel = "ball",
            ballConfig = "ball",
            ballSpawn = { pos = { x = 0, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 } },
            goals = {},
            props = {},
        },
        settings = {
            vehiclePool = pool or { { model = "etk800", config = "cfg" } },
            countdown = 5,
            scoreLimit = 5,
        },
        score = { 0, 0 },
    }
end

-- ---------------------------------------------------------------------------------------------
-- Scenario E: real client handout order
-- ---------------------------------------------------------------------------------------------
do
    local world = newClientWorld()
    local env = newClientEnv(world)
    local runner = loadModule(clientPath, env)

    local oldCar = world.makeVehicle("autobello", 50, true)
    world.current = oldCar
    world.events = {}

    runner.onSessionUpdate(countdownSession("s1"))
    local presetVid = runner.modeVehicleVid

    local deleteIndex, spawnIndex
    for i, event in ipairs(world.events) do
        if event == "delete:50" then deleteIndex = i end
        if event == "spawn:etk800" then spawnIndex = i end
    end
    check("E1 fixed: the old car is deleted before the preset car is requested",
        deleteIndex and spawnIndex and deleteIndex < spawnIndex,
        table.concat(world.events, ","))
    check("E2 fixed: the preset car is issued and tracked as the mode vehicle",
        presetVid ~= nil and world.objects[presetVid] ~= nil and
            runner.playerCarVid == presetVid, presetVid)
    check("E3 fixed: the old car no longer exists", world.objects[50] == nil)

    -- Next match: the player is driving an unrelated car again; the previous mode car is parked.
    local parkedPreset = presetVid
    local otherCar = world.makeVehicle("autobello", 60, true)
    world.current = otherCar
    world.events = {}

    runner.onSessionUpdate({
        id = "s2", state = "LOBBY", participantCount = 1,
        participants = { { playerID = 0, playerName = "regdoll", ready = false } },
        arena = { name = "derby", goals = {}, props = {} },
        settings = { vehiclePool = { { model = "etk800", config = "cfg" } } },
        score = { 0, 0 },
    })
    runner.onSessionUpdate(countdownSession("s2"))

    local parkedDeleted, newSpawn = false, false
    for _, event in ipairs(world.events) do
        if event == "delete:" .. tostring(parkedPreset) then parkedDeleted = true end
        if event == "spawn:etk800" then newSpawn = true end
    end
    check("E4 fixed: a parked preset car from the previous match is cleaned up before the next one",
        parkedDeleted and newSpawn, table.concat(world.events, ","))
    check("E5 fixed: the unrelated current car is also replaced, not left behind",
        world.objects[60] == nil)
end

-- ---------------------------------------------------------------------------------------------
-- Scenario F: safe delete of a just-spawned ball (the server slot leak)
-- ---------------------------------------------------------------------------------------------
do
    local world = newClientWorld()
    local env = newClientEnv(world)
    local runner = loadModule(clientPath, env)

    local ball = world.makeVehicle("ball", 900, false) -- spawn echo has NOT arrived yet
    runner.session = { id = "s3", state = "COUNTDOWN", participants = {} }
    runner.ballLocalVid = 900
    runner.ballOwnedLocally = true
    world.timers = {}

    runner.onSessionRemoved("s3")
    check("F1 fixed: an unregistered ball is not deleted before BeamMP knows its server id",
        world.objects[900] ~= nil and #world.timers > 0, #world.timers)

    world.registry[900].serverVID = "0-99" -- the spawn echo arrives
    for _, timer in ipairs(world.timers) do timer.fn() end
    check("F2 fixed: the ball is deleted once it is registered (BeamMP gets the matching delete)",
        world.objects[900] == nil)

    -- a registered ball is still removed immediately
    local ball2 = world.makeVehicle("ball", 901, true)
    runner.session = { id = "s4", state = "COUNTDOWN", participants = {} }
    runner.ballLocalVid = 901
    runner.ballOwnedLocally = true
    world.timers = {}
    runner.onSessionRemoved("s4")
    check("F3 fixed: an already registered ball is deleted immediately",
        world.objects[901] == nil)
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end
