-- SPDX-License-Identifier: GPL-3.0-only
-- Integration regression tests for Issue #222 settings, protocol flags,
-- night density ramp, catalog cap reset, and Stage 1 sim toggles.

-- 1. Server config.lua defaults, normalization, and strict validation
do
    local configChunk = assert(loadfile("BeamJoyServer/services/config.lua"))
    local stored = {
        Traffic = {
            ghostGreenWave = "bad",
            ghostLaneOffset = 1,
            ghostMainRoadPriority = false,
            ghostNightDensityPct = 999,
            ghostCatalogCap = 15,
            ghostOvertake = 0 / 0,
            ghostBodyMotion = true,
        },
    }
    local function assign(target, source)
        for key, value in pairs(source) do
            target[key] = type(value) == "table" and assign(target[key] or {}, value) or value
        end
        return target
    end
    local rx = {}
    local saved
    setfenv(configChunk, setmetatable({
        Table = function(t) return setmetatable(t or {}, { __index = { insert = table.insert } }) end,
        dao_config = { get = function() return stored end, save = function(d) saved = d end },
        dao_whitelist = { read = function() return '{"Enabled":false,"PlayerNames":[]}' end, save = function() end },
        utils_json = { parse = function() return { Enabled = false, PlayerNames = {} } end },
        services_lang = { langs = { ["en-US"] = true } },
        services_consoleCommands = { register = function() end },
        communications_rx = { addHandler = function(name, fn) rx[name] = fn end },
        communications_tx = { sendToPlayer = function() end },
        services_players = { players = { forEach = function() end } },
        services_permissions = { hasAllPermissions = function() return true end },
        BJ_PERMISSIONS = { SetConfig = "SetConfig", Whitelist = "Whitelist" },
        LogError = function(msg) return nil, msg end,
        table = setmetatable({
            assign = assign,
            clone = function(value) return assign({}, value) end,
            forEach = function(values, fn) for key, value in pairs(values) do fn(value, key) end end,
            length = function(values) return #values end,
            filter = function(values) return values end,
            compare = function(a, b) return #a == #b end,
        }, { __index = table }),
    }, { __index = _G }))
    local cfg = configChunk()
    cfg.onInit()
    local t = cfg.data.Traffic
    assert(t.ghostGreenWave == true, "invalid bool normalized to default true")
    assert(t.ghostLaneOffset == true, "numeric bool normalized to default true")
    assert(t.ghostMainRoadPriority == false, "valid bool preserved")
    assert(t.ghostNightDensityPct == 100, "out-of-range int normalized to default 100")
    assert(t.ghostCatalogCap == 8, "out-of-range cap normalized to default 8")
    assert(t.ghostOvertake == 0.30, "NaN float normalized to default 0.30")
    assert(t.ghostBodyMotion == true, "valid false-default bool preserved")
    assert(t.ghostUseCustomPlates == nil and t.ghostUseExtendedPalette == nil)

    -- Strict validation in cfg.set
    local ok = cfg.set({}, "Traffic", { ghostNightDensityPct = 70, ghostCatalogCap = 10, ghostEmissiveLights = true })
    assert(ok, "valid partial update succeeds")
    assert(cfg.data.Traffic.ghostNightDensityPct == 70)
    assert(cfg.data.Traffic.ghostCatalogCap == 10)
    assert(cfg.data.Traffic.ghostEmissiveLights == true)
    assert(cfg.data.Traffic.ghostBodyMotion == true, "missing keys keep server value")

    local _, err1 = cfg.set({}, "Traffic", { ghostNightDensityPct = 49 })
    assert(err1 ~= nil, "below-min ghostNightDensityPct rejected")
    local _, err2 = cfg.set({}, "Traffic", { ghostCatalogCap = 12.5 })
    assert(err2 ~= nil, "non-integer ghostCatalogCap rejected")
    local _, err3 = cfg.set({}, "Traffic", { ghostOvertake = math.huge })
    assert(err3 ~= nil, "infinite ghostOvertake rejected")
    local _, err4 = cfg.set({}, "Traffic", { ghostGreenWave = "true" })
    assert(err4 ~= nil, "string bool rejected")
    assert(cfg.data.Traffic.ghostNightDensityPct == 70, "rejected updates do not mutate state")
end

-- 2. Stage 1 sim toggles: ghostLaneOffset, ghostGreenWave, ghostMainRoadPriority
do
    local e = {
        id = 1, from = 1, to = 2,
        a = { x = 0, y = 0, z = 0 }, b = { x = 100, y = 0, z = 0 },
        dx = 1, dy = 0, dz = 0, length = 100, speed = 15,
        lanes = { 1.75 }, rA = 3.5, rB = 3.5, next = {},
    }
    local roadsStub = {
        closest = function() return e, 10, 1 end,
        point = function(_, s) return s, 1.75, 0 end,
        nearby = function() return { e } end,
        laneLat = function() return 1.75 end,
        pointLat = function(_, s, lat) return s, -lat, 0 end,
    }
    package.loaded["ge/extensions/beamjoy/ghostTrafficRoads"] = roadsStub
    local sim = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTrafficSim.lua")
    sim.reset()
    sim.setFoci({ { 1, 0, 0 } })
    sim.setSettings({ ghostLaneOffset = false })
    sim.restore({ { 1, 100, -17, 90, 100, 1 } })
    sim.advance(0.1)
    local _, yOff = sim.pose(1)
    assert(type(yOff) == "number")
    sim.setSettings({ ghostLaneOffset = true, ghostGreenWave = false, ghostMainRoadPriority = false })
    sim.reset()
end

-- 3. Client ghostTraffic.lua: includeFlags gated on BOTH ghostSnapshotFlags AND ghostEmissiveLights,
--    and night density polling (<= 1 Hz) + smooth ~10s ramp passed to sim.fill
do
    local handlers, sentEvents = {}, {}
    local snapshotCalls, fillCalls = {}, {}
    local renderSettings, poolSettings, simSettings
    local todValue, lightValue = { time = 0.0 }, { isNight = false }
    local envTodCalls, envLightCalls = 0, 0

    local fakeRoads = {
        build = function() return true end,
        beginFrame = function() end,
        reset = function() end,
    }
    local fakeSim = {
        setCatalog = function() end,
        setSettings = function(s) simSettings = s end,
        setFoci = function() end,
        setObstacles = function() end,
        setSignals = function() end,
        restore = function() end,
        advanceStep = function() end,
        fill = function(limit, perPlayer, autoDist, density)
            fillCalls[#fillCalls + 1] = density
        end,
        snapshot = function(includeFlags)
            snapshotCalls[#snapshotCalls + 1] = includeFlags
            return { { 1, 100, 200, 0, 50, 1 } }
        end,
        pause = function() end,
        resume = function() end,
        reset = function() end,
    }
    local fakeRender = {
        setSettings = function(s) renderSettings = s end,
        reset = function() end,
        update = function() end,
        receive = function() end,
        hideGhost = function() end,
        showGhost = function() end,
        getPose = function() end,
    }
    local fakeBake = {
        setCatalog = function() end,
        update = function() return { default = "mesh" } end,
        getStatus = function() return nil end,
        reset = function() end,
    }
    local base = "ge/extensions/beamjoy/ghostTraffic"
    package.loaded[base .. "Roads"] = fakeRoads
    package.loaded[base .. "Sim"] = fakeSim
    package.loaded[base .. "Render"] = fakeRender
    package.loaded[base .. "Bake"] = fakeBake

    core_environment = {
        getTimeOfDay = function() envTodCalls = envTodCalls + 1; return todValue end,
        getLightState = function() envLightCalls = envLightCalls + 1; return lightValue end,
    }
    getCameraPosition = function() return { x = 0, y = 0, z = 0 } end
    jsonEncode = function() return "[]" end
    TriggerServerEvent = function(ev, data) sentEvents[#sentEvents + 1] = { ev, data } end
    beamjoy_ghostTrafficPool = {
        handlers = function() return {} end,
        clear = function() end,
        start = function() end,
        setCatalog = function() end,
        setSettings = function(s) poolSettings = s end,
        getOwnPlayerVehicle = function() return nil end,
        update = function() return {} end,
        getStatus = function() return nil end,
        collectVehicles = function() return {} end,
    }
    beamjoy_traffic = {
        data = { backend = "ghost", models = { "simple_traffic" } },
        isNativeIdle = function() return true end,
    }
    beamjoy_communications = {
        addHandler = function(name, fn) handlers[name] = fn; return name end,
        removeHandler = function() end,
        send = function() end,
    }
    beamjoy_communications_ui = {
        addHandler = function() return "ui" end,
        send = function() end,
    }

    local client = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/ghostTraffic.lua")
    client.onInit()

    -- Legacy server (ghostSnapshotFlags = false): includeFlags must be false even when emissiveLights is true
    handlers.ghostTrafficHostAssign({
        generation = 1, lastSnapshot = {}, foci = { { 1, 0, 0 } },
        maxGhosts = 100, ghostSnapshotFlags = false, catalogConfirmed = true,
        catalog = { { model = "simple_traffic", config = "vivace_base", weight = 100 } },
        settings = { ghostEmissiveLights = true, ghostNightDensityPct = 100 },
    })
    client.onUpdate(0.25, 0.25)
    assert(snapshotCalls[#snapshotCalls] == false, "includeFlags must be false without server ghostSnapshotFlags")
    assert(envTodCalls == 0 and envLightCalls == 0, "do not poll env when ghostNightDensityPct == 100")

    -- Server supports ghostSnapshotFlags = true + emissiveLights = true -> includeFlags = true
    handlers.ghostTrafficState({
        active = true, generation = 1, maxGhosts = 100,
        ghostSnapshotFlags = true, catalogConfirmed = true,
        catalog = { { model = "simple_traffic", config = "vivace_base", weight = 100 } },
        settings = { ghostEmissiveLights = true, ghostNightDensityPct = 50 },
    })
    client.onUpdate(0.25, 0.25)
    assert(snapshotCalls[#snapshotCalls] == true, "includeFlags must be true when server supports flags and setting is on")
    assert(envTodCalls == 1 and envLightCalls == 1, "env polled on first tick when nightDensityPct < 100")
    assert(fillCalls[#fillCalls] == 1.0, "daytime density stays 1.0")

    -- Rate limit <= 1 Hz: next tick at +0.25s must NOT re-poll
    client.onUpdate(0.25, 0.25)
    assert(envTodCalls == 1, "env polling must be rate-limited to <= 1 Hz")

    -- Midnight (time = 0.5 -> hour 0) with ghostNightDensityPct = 50 ramps toward 0.5 over ~10s
    todValue = { time = 0.5 }
    for _ = 1, 20 do client.onUpdate(0.25, 0.25) end -- +5s
    local midRamp = fillCalls[#fillCalls]
    assert(midRamp < 0.9 and midRamp > 0.55, "mid-ramp density should be between 0.55 and 0.9, got " .. tostring(midRamp))
    for _ = 1, 30 do client.onUpdate(0.25, 0.25) end -- +7.5s more (total 12.5s)
    assert(math.abs(fillCalls[#fillCalls] - 0.5) < 1e-6, "night density settles at 0.5")

    -- Dusk (time = 0.25 -> hour 18): half strength -> target 0.75
    todValue = { time = 0.25 }
    for _ = 1, 40 do client.onUpdate(0.25, 0.25) end
    assert(math.abs(fillCalls[#fillCalls] - 0.75) < 1e-6, "dusk density settles at 0.75")

    -- Fallback when getTimeOfDay returns nil: use isNight
    todValue, lightValue = nil, { isNight = true }
    for _ = 1, 40 do client.onUpdate(0.25, 0.25) end
    assert(math.abs(fillCalls[#fillCalls] - 0.5) < 1e-6, "isNight fallback settles at 0.5")

    -- emissiveLights off disables includeFlags even if server supports flags
    handlers.ghostTrafficState({
        active = true, generation = 1, maxGhosts = 100,
        ghostSnapshotFlags = true, catalogConfirmed = true,
        catalog = { { model = "simple_traffic", config = "vivace_base", weight = 100 } },
        settings = { ghostEmissiveLights = false, ghostNightDensityPct = 100 },
    })
    client.onUpdate(0.25, 0.25)
    assert(snapshotCalls[#snapshotCalls] == false, "includeFlags must be false when emissiveLights is off")
    assert(simSettings and renderSettings and poolSettings)
end

print("ghost traffic integration regression PASS")
