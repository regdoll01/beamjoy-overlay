-- Regression tests for upgraded opaque steel truss Football goals in footballRunner.lua
-- and specific chatFootball failure handling in footballGrid.lua.
-- Run: luajit tests/football_goals_regression.lua
local failures = 0
local checks = 0

local function expect(name, cond, detail)
    checks = checks + 1
    if not cond then
        failures = failures + 1
        io.stderr:write("FAIL: " .. name .. (detail and (" (" .. tostring(detail) .. ")") or "") .. "\n")
    end
end

local function approx(a, b, eps)
    return math.abs(a - b) <= (eps or 1e-3)
end

local ALLOWED_SHAPES = {
    ["art/shapes/race/rally/rally_assets/s_trusssystem_01.dae"] = true,
    ["art/shapes/race/rally/rally_assets/s_trusssystem_03.dae"] = true,
    ["art/shapes/race/s_concrete_race_barrier.dae"] = true,
    ["art/shapes/race/rally/rally_assets/s_spectator_grid_center.dae"] = true,
    ["art/shapes/race/rally/rally_assets/s_rally_gazebo_mod_cover_blastr_3x3.dae"] = true,
    ["art/shapes/race/rally/rally_assets/s_rally_gazebo_mod_cover_rotopad_3x3.dae"] = true,
}
local CANOPY = {
    [1] = "art/shapes/race/rally/rally_assets/s_rally_gazebo_mod_cover_blastr_3x3.dae",
    [2] = "art/shapes/race/rally/rally_assets/s_rally_gazebo_mod_cover_rotopad_3x3.dae",
}
-- only the barrier ships a Colmesh node; canopies are decorative and never collide
local COLLISION_BY_SHAPE = {
    ["art/shapes/race/rally/rally_assets/s_trusssystem_01.dae"] = "Visible Mesh Final",
    ["art/shapes/race/rally/rally_assets/s_trusssystem_03.dae"] = "Visible Mesh Final",
    ["art/shapes/race/rally/rally_assets/s_spectator_grid_center.dae"] = "Visible Mesh Final",
    ["art/shapes/race/s_concrete_race_barrier.dae"] = "Collision Mesh",
}

-- Torque3D TSStatic:setPosRot applies the conjugate (-qx, -qy, -qz, qw) of a standard
-- right-handed quaternion (verified live in BeamNG 0.40 across North/Straight Up/East/South).
local function quatRotateVec(q, vx, vy, vz)
    local qx, qy, qz, qw = -q.x, -q.y, -q.z, q.w
    local tx = 2 * (qy * vz - qz * vy)
    local ty = 2 * (qz * vx - qx * vz)
    local tz = 2 * (qx * vy - qy * vx)
    return vx + qw * tx + (qy * tz - qz * ty),
        vy + qw * ty + (qz * tx - qx * tz),
        vz + qw * tz + (qx * ty - qy * tx)
end

local function newVec3(x, y, z)
    if type(x) == "table" then x, y, z = x.x, x.y, x.z end
    local v = { x = x, y = y, z = z }
    local mt = {}
    mt.__index = {
        length = function(self) return math.sqrt(self.x ^ 2 + self.y ^ 2 + self.z ^ 2) end,
        normalized = function(self)
            local len = self:length()
            if len < 1e-9 then return newVec3(0, 0, 0) end
            return newVec3(self.x / len, self.y / len, self.z / len)
        end,
        dot = function(a, b) return a.x * b.x + a.y * b.y + a.z * b.z end,
        cross = function(a, b)
            return newVec3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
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

local function makeClientHarness()
    local state = {
        sceneByName = {},
        createdObjects = {},
        createdCountByClass = {},
        loadJsonMaterialsCalls = 0,
        setPosRotCalls = 0,
        failCreateClass = nil,
        failAfterN = nil,
        failRegisterClass = nil,
        failSetFieldKey = nil,
        failSetPosRotAfterN = nil,
        failSetPosRotReturnsFalse = false,
        failSetFieldClass = nil,
        reloadCollisionCalls = 0,
        groundDelta = nil,
        failSetPositionClass = nil,
        failSetPositionReturnsFalse = false,
        propsShowCalls = 0,
        propsHideCalls = 0,
        missionGroupObjects = {},
    }

    local env = setmetatable({}, { __index = _G })
    env.table = setmetatable({}, { __index = table })
    env.table.find = function(list, pred)
        for _, v in ipairs(list) do
            if pred(v) then return v end
        end
    end
    env.table.filter = function(list, pred)
        local out = {}
        for _, v in ipairs(list) do
            if pred(v) then out[#out + 1] = v end
        end
        return out
    end
    env.math = setmetatable({ clamp = function(v, lo, hi) return math.max(lo, math.min(hi, v)) end },
        { __index = math })
    env.vec3 = newVec3
    env.quatFromDir = function() return { x = 0, y = 0, z = 0, w = 1 } end
    env.GetCurrentTimeMillis = function() return 1000 end
    env.LogInfo, env.LogWarn, env.LogError, env.LogDebug = function() end, function() end,
        function() end, function() end
    env.MPConfig = { getNickname = function() return "driver" end }
    env.async = { delayTask = function() end, removeTask = function() end }
    env.extensions = { hook = function() end }
    env.be = {
        getObjectByID = function() return nil end,
        enterVehicle = function() end,
        getSurfaceHeightBelow = function(_, pt)
            if state.groundDelta then return state.groundDelta(pt) end
            return pt.z - 10
        end,
        reloadCollision = function() state.reloadCollisionCalls = state.reloadCollisionCalls + 1 end,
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
        getValue = function() return false end,
        setValue = function() end,
    }
    env.beamjoy_communications_ui = { closeWindow = function() end, addHandler = function() end, send = function() end }
    env.beamjoy_communications = { send = function() end, addHandler = function() end }
    env.beamjoy_props = {
        show = function() state.propsShowCalls = state.propsShowCalls + 1 end,
        hide = function() state.propsHideCalls = state.propsHideCalls + 1 end,
    }
    env.beamjoy_vehiclePresets = { getById = function() return nil end }
    env.beamjoy_football = { applySessionTick = function() end }
    env.beamjoy_vehicles = {
        WALKING = "unicycle",
        TYPES = { PROP = "Prop", TRAILER = "Trailer" },
        getCurrentOwn = function() return nil end,
        getAllVehicleConfigs = function() return {} end,
        getVehicle = function() return nil end,
        getVehicleByRemoteID = function() return nil end,
        getVehiclePositionRotation = function() return nil end,
        getCurrentConfigIdentity = function() return nil end,
        setFreeze = function() end,
        setGhostReason = function() end,
        setVehiclePositionRotation = function() end,
        paint = function() end,
    }
    env.core_vehicles = { spawnNewVehicle = function() return nil end }
    env.MPVehicleGE = { applyQueuedEvents = function() end }
    env.loadJsonMaterialsFile = function()
        state.loadJsonMaterialsCalls = state.loadJsonMaterialsCalls + 1
    end
    local missionGroup = {
        addObject = function(_, obj)
            state.missionGroupObjects[#state.missionGroupObjects + 1] = obj
        end,
    }
    env.scenetree = {
        findObject = function(name)
            if name == "MissionGroup" then return missionGroup end
            return state.sceneByName[name]
        end,
    }
    env.simObjectExists = function(obj)
        return obj ~= nil and obj._deleted ~= true and obj._registered == true
    end
    env.createObject = function(className)
        state.createdCountByClass[className] = (state.createdCountByClass[className] or 0) + 1
        if state.failCreateClass == className then
            if state.failAfterN == nil or state.createdCountByClass[className] >= state.failAfterN then
                error("mock createObject failure for " .. tostring(className))
            end
        end
        local obj = {
            _class = className,
            _fields = {},
            _deleted = false,
            _registered = false,
            _name = nil,
            _pos = nil,
            _rot = nil,
            canSave = true,
            scale = nil,
        }
        function obj:setField(k, _, v)
            if state.failSetFieldKey == k and (state.failSetFieldClass == nil
                or state.failSetFieldClass == self._class) then
                error("mock setField failure for " .. tostring(k))
            end
            self._fields[k] = v
        end
        function obj:registerObject(name)
            if state.failRegisterClass == self._class then return false end
            self._name = name
            self._registered = true
            if name and name ~= "" then state.sceneByName[name] = self end
            return true
        end
        function obj:setPosition(pos)
            if state.failSetPositionClass == self._class then
                if state.failSetPositionReturnsFalse then return false end
                error("mock setPosition failure for " .. tostring(self._class))
            end
            self._pos = pos
            return true
        end
        function obj:setPosRot(x, y, z, qx, qy, qz, qw)
            state.setPosRotCalls = state.setPosRotCalls + 1
            if state.failSetPosRotAfterN ~= nil and state.setPosRotCalls >= state.failSetPosRotAfterN then
                error("mock setPosRot failure")
            end
            if state.failSetPosRotReturnsFalse then return false end
            self._pos = { x = x, y = y, z = z }
            self._rot = { x = qx, y = qy, z = qz, w = qw }
            return true
        end
        function obj:delete()
            self._deleted = true
            if self._name and state.sceneByName[self._name] == self then
                state.sceneByName[self._name] = nil
            end
        end
        state.createdObjects[#state.createdObjects + 1] = obj
        return obj
    end

    local function liveObjects(className)
        local out = {}
        for _, obj in ipairs(state.createdObjects) do
            if (className == nil or obj._class == className) and env.simObjectExists(obj) then
                out[#out + 1] = obj
            end
        end
        return out
    end

    local chunk, err = loadfile("BeamJoyClient/lua/ge/extensions/beamjoy/footballRunner.lua")
    assert(chunk, err)
    setfenv(chunk, env)
    local runner = chunk()
    return runner, state, liveObjects
end

local function makeSession(id, stateName, goals, props)
    return {
        id = id,
        state = stateName,
        participants = {
            { playerID = 1, playerName = "driver", team = 1, ready = true },
        },
        arena = {
            name = "Derby",
            goals = goals,
            props = props or {},
        },
        settings = { vehiclePool = {} },
        score = { 0, 0 },
    }
end

local function assertStrictOpaqueGoals(label, state, liveObjects, expectShortTruss, collide)
    expect(label .. " never calls loadJsonMaterialsFile", state.loadJsonMaterialsCalls == 0)
    expect(label .. " creates 0 ProceduralMesh", #liveObjects("ProceduralMesh") == 0)
    expect(label .. " creates 0 custom Material", #liveObjects("Material") == 0)
    local statics = liveObjects("TSStatic")
    expect(label .. " creates TSStatic parts", #statics > 0)
    local seenShapes = {}
    for _, obj in ipairs(statics) do
        local shape = obj._fields.shapeName
        expect(label .. " uses allowed global opaque shape", ALLOWED_SHAPES[shape] == true, shape)
        local expectedCollision = collide and COLLISION_BY_SHAPE[shape] or "None"
        expect(label .. " collisionType " .. expectedCollision,
            obj._fields.collisionType == expectedCollision, tostring(obj._fields.collisionType))
        expect(label .. " decalType None", obj._fields.decalType == "None")
        expect(label .. " canSave false", obj.canSave == false)
        expect(label .. " no instanceColor override", obj._fields.instanceColor == nil)
        expect(label .. " valid positive scale",
            obj.scale ~= nil and obj.scale.x > 0 and obj.scale.y > 0 and obj.scale.z > 0)
        seenShapes[shape] = true
    end
    for shape in pairs(ALLOWED_SHAPES) do
        if expectShortTruss ~= false or shape ~= "art/shapes/race/rally/rally_assets/s_trusssystem_03.dae" then
            expect(label .. " includes " .. shape, seenShapes[shape] == true)
        end
    end
    for _, light in ipairs(liveObjects("PointLight")) do
        expect(label .. " PointLight canSave false", light.canSave == false)
        expect(label .. " PointLight castShadows false", light._fields.castShadows == "false")
    end
end

-- 1. Orientation & clearance checks across North, South, East, and Derby diagonal
do
    local cases = {
        { name = "North", fx = 0, fy = 1, w = 8, h = 3, d = 2 },
        { name = "South", fx = 0, fy = -1, w = 8, h = 3, d = 2 },
        { name = "East", fx = 1, fy = 0, w = 10, h = 4, d = 3 },
        { name = "DerbyDiag", fx = -0.726737, fy = -0.686916, w = 8, h = 3, d = 2 },
    }
    for _, c in ipairs(cases) do
        local runner, state, liveObjects = makeClientHarness()
        local flen = math.sqrt(c.fx * c.fx + c.fy * c.fy)
        local nfx, nfy = c.fx / flen, c.fy / flen
        local rx, ry = nfy, -nfx
        local g1 = { pos = { x = 100, y = 200, z = 126 }, dir = { x = c.fx, y = c.fy, z = 0 },
            width = c.w, height = c.h, depth = c.d }
        local g2 = { pos = { x = -100, y = -200, z = 126 }, dir = { x = -c.fx, y = -c.fy, z = 0 },
            width = c.w, height = c.h, depth = c.d }
        local session = makeSession("sess-" .. c.name, "PLAY", { g1, g2 })
        expect(c.name .. " builds goal cages", runner.ensureGoalCages(session) == true)
        assertStrictOpaqueGoals(c.name, state, liveObjects, c.h == 3)

        local info = runner.getGoalCageInfo()
        expect(c.name .. " spawns 4 team beacon lights", #liveObjects("PointLight") == 4)
        local p1 = info.goals[1].prefix
        local p2 = info.goals[2].prefix
        expect(c.name .. " team 1 blue light color",
            state.sceneByName[p1 .. "_light_l"]._fields.color == "0.2 0.55 1 1")
        expect(c.name .. " team 2 red light color",
            state.sceneByName[p2 .. "_light_l"]._fields.color == "1 0.28 0.2 1")

        -- Verify conjugated Torque3D quaternions for posts, crossbars, side depth bars, and barriers
        local post = state.sceneByName[p1 .. "_fl_t1"]
        expect(c.name .. " front post exists", post ~= nil)
        local pyx, pyy, pyz = quatRotateVec(post._rot, 0, 1, 0)
        expect(c.name .. " front post +Y aligns to outward",
            approx(pyx, nfx) and approx(pyy, nfy) and approx(pyz, 0))

        local frontBeam = state.sceneByName[p1 .. "_beam_front_top_0"]
        expect(c.name .. " front crossbar exists", frontBeam ~= nil)
        local fbzx, fbzy, fbzz = quatRotateVec(frontBeam._rot, 0, 0, 1)
        expect(c.name .. " front crossbar +Z aligns to right",
            approx(fbzx, rx) and approx(fbzy, ry) and approx(fbzz, 0))

        local backBeam = state.sceneByName[p1 .. "_beam_back_top_0"]
        expect(c.name .. " rear crossbar exists", backBeam ~= nil)
        local bbzx, bbzy, bbzz = quatRotateVec(backBeam._rot, 0, 0, 1)
        expect(c.name .. " rear crossbar +Z aligns to right",
            approx(bbzx, rx) and approx(bbzy, ry) and approx(bbzz, 0))

        local sideBeam = state.sceneByName[p1 .. "_beam_side_top_l_0"]
        expect(c.name .. " side top depth bar exists", sideBeam ~= nil)
        local sbzx, sbzy, sbzz = quatRotateVec(sideBeam._rot, 0, 0, 1)
        expect(c.name .. " side top depth bar +Z aligns to -outward",
            approx(sbzx, -nfx) and approx(sbzy, -nfy) and approx(sbzz, 0))

        local barrier = state.sceneByName[p1 .. "_bar_l"]
        expect(c.name .. " flanking barrier exists", barrier ~= nil)
        local brx, bry, brz = quatRotateVec(barrier._rot, 1, 0, 0)
        expect(c.name .. " flanking barrier +X aligns to right",
            approx(brx, rx) and approx(bry, ry) and approx(brz, 0))

        -- Verify opening is 100% unobstructed
        local parts = runner.buildGoalCageParts(g1, 1)
        local halfW = c.w * 0.5
        for _, part in ipairs(parts) do
            if part.tag:match("^fl_") or part.tag:match("^fr_")
                or part.tag:match("^bl_") or part.tag:match("^br_") then
                local innerAbsV = math.abs(part.v) - 0.2 * part.sx
                expect(c.name .. " post " .. part.tag .. " outside width",
                    innerAbsV >= halfW - 1e-4, string.format("inner=%.4f half=%.4f", innerAbsV, halfW))
            elseif part.tag:match("^bar_") then
                local innerAbsV = math.abs(part.v) - 1.535 * part.sx
                expect(c.name .. " barrier " .. part.tag .. " outside post",
                    innerAbsV > halfW + 0.4, string.format("inner=%.4f half=%.4f", innerAbsV, halfW))
            elseif part.tag:match("^beam_front_top_") or part.tag:match("^beam_back_top_")
                or part.tag:match("^beam_side_top_") then
                expect(c.name .. " top beam " .. part.tag .. " above opening height",
                    part.w - 0.2 * part.sx >= c.h - 1e-4)
            end
        end

        runner.clearGoalCages()
        expect(c.name .. " clear leaves 0 live objects", #liveObjects(nil) == 0)
    end
end

-- 2. Lifecycle: COUNTDOWN -> PLAY reuses cached objects; FINISHED/LOBBY/Leave/EndMission/Unload clean up
do
    local runner, state, liveObjects = makeClientHarness()
    local goals = {
        { pos = { x = 10, y = 0, z = 0 }, dir = { x = -1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
        { pos = { x = -10, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
    }
    runner.onSessionUpdate(makeSession("s-life", "COUNTDOWN", goals))
    local countAfterCountdown = #liveObjects(nil)
    local createsAfterCountdown = #state.createdObjects
    expect("COUNTDOWN spawns goal cages", countAfterCountdown > 0)

    runner.onSessionUpdate(makeSession("s-life", "PLAY", goals))
    expect("PLAY reuses cached goal cages without rebuild",
        #liveObjects(nil) == countAfterCountdown and #state.createdObjects == createsAfterCountdown)
    expect("empty user arena.props calls hide instead of show", state.propsShowCalls == 0)

    runner.onSessionUpdate(makeSession("s-life", "FINISHED", goals))
    expect("FINISHED clears all goal cage objects", #liveObjects(nil) == 0)

    runner.onSessionUpdate(makeSession("s-life", "PLAY", goals))
    expect("re-entering PLAY rebuilds goal cages", #liveObjects(nil) == countAfterCountdown)
    runner.onClientEndMission()
    expect("onClientEndMission clears all goal cage objects", #liveObjects(nil) == 0)

    runner.onSessionUpdate(makeSession("s-life", "PLAY", goals))
    runner.onExtensionUnloaded()
    expect("onExtensionUnloaded clears all goal cage objects", #liveObjects(nil) == 0)

    runner.onSessionUpdate(makeSession("s-life", "PLAY", goals))
    runner.onServerLeave()
    expect("onServerLeave clears all goal cage objects", #liveObjects(nil) == 0)

    runner.onSessionUpdate(makeSession("s-life", "PLAY", goals))
    runner.onSessionUpdate(makeSession("s-life", "LOBBY", goals))
    expect("LOBBY clears all goal cage objects", #liveObjects(nil) == 0)
end

-- 3. Fail-safe cleanup on setField / registerObject / setPosRot / PointLight failures
do
    local g = {
        { pos = { x = 0, y = 0, z = 0 }, dir = { x = 0, y = 1, z = 0 }, width = 8, height = 3, depth = 2 },
    }
    local s = makeSession("s-fail", "PLAY", g)

    do
        local runner, state, liveObjects = makeClientHarness()
        state.failSetFieldKey = "collisionType"
        expect("setField failure returns false", runner.ensureGoalCages(s) == false)
        expect("setField failure deletes unregistered TSStatic",
            #state.createdObjects == 1 and state.createdObjects[1]._deleted == true)
        expect("setField failure leaks 0 objects", #liveObjects(nil) == 0)
    end

    do
        local runner, state, liveObjects = makeClientHarness()
        state.failRegisterClass = "TSStatic"
        expect("registerObject failure returns false", runner.ensureGoalCages(s) == false)
        expect("registerObject failure deletes unregistered TSStatic",
            state.createdObjects[1]._deleted == true)
        expect("registerObject failure leaks 0 objects", #liveObjects(nil) == 0)
    end

    do
        local runner, state, liveObjects = makeClientHarness()
        state.failSetPosRotAfterN = 4
        expect("setPosRot failure returns false", runner.ensureGoalCages(s) == false)
        expect("setPosRot failure leaks 0 objects", #liveObjects(nil) == 0)
    end

    do
        local runner, state, liveObjects = makeClientHarness()
        state.failRegisterClass = "PointLight"
        expect("PointLight registerObject failure still builds gantry", runner.ensureGoalCages(s) == true)
        expect("PointLight registerObject failure leaves TSStatic visible and 0 lights",
            #liveObjects("TSStatic") > 0 and #liveObjects("PointLight") == 0)
        local deletedLights = 0
        for _, obj in ipairs(state.createdObjects) do
            if obj._class == "PointLight" and obj._deleted == true then deletedLights = deletedLights + 1 end
        end
        expect("PointLight registerObject failure deletes unregistered lights directly", deletedLights == 2)
    end

    for _, returnsFalse in ipairs({ false, true }) do
        local runner, state, liveObjects = makeClientHarness()
        state.failSetPositionClass = "PointLight"
        state.failSetPositionReturnsFalse = returnsFalse
        local tag = returnsFalse and "false" or "throw"
        expect("PointLight setPosition " .. tag .. " still builds gantry", runner.ensureGoalCages(s) == true)
        expect("PointLight setPosition " .. tag .. " leaves 0 lights", #liveObjects("PointLight") == 0)
        local deletedLights = 0
        for _, obj in ipairs(state.createdObjects) do
            if obj._class == "PointLight" and obj._deleted == true then deletedLights = deletedLights + 1 end
        end
        expect("PointLight setPosition " .. tag .. " deleted both registered lights", deletedLights == 2)
    end
end

-- 4. goalCrossed scoring geometry remains intact
do
    local runner = makeClientHarness()
    runner.ballWidth, runner.ballHeight = 0.6, 0.6
    local goal = { pos = { x = 0, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 }, width = 8, height = 3 }
    expect("goalCrossed accepts center shot", runner.goalCrossed(newVec3(1, 0, 1.2), newVec3(-1, 0, 1.2), goal) == true)
    expect("goalCrossed accepts upper shot", runner.goalCrossed(newVec3(1, 0, 2.8), newVec3(-1, 0, 2.8), goal) == true)
    expect("goalCrossed rejects underground shot", runner.goalCrossed(newVec3(1, 0, -1), newVec3(-1, 0, -1), goal) == false)
    expect("goalCrossed rejects wide shot", runner.goalCrossed(newVec3(1, 5, 1.2), newVec3(-1, 5, 1.2), goal) == false)
end

-- 4b. Netting, team colour canopies and goalCollision on North/South/East/DerbyDiag
do
    local cases = {
        { name = "North", fx = 0, fy = 1, w = 8, h = 3, d = 2 },
        { name = "South", fx = 0, fy = -1, w = 8, h = 3, d = 2 },
        { name = "East", fx = 1, fy = 0, w = 10, h = 4, d = 3 },
        { name = "DerbyDiag", fx = -0.726737, fy = -0.686916, w = 8, h = 3, d = 2 },
    }
    for _, c in ipairs(cases) do
        local flen = math.sqrt(c.fx * c.fx + c.fy * c.fy)
        local nfx, nfy = c.fx / flen, c.fy / flen
        local rx, ry = nfy, -nfx
        local g1 = { pos = { x = 100, y = 200, z = 126 }, dir = { x = c.fx, y = c.fy, z = 0 },
            width = c.w, height = c.h, depth = c.d }
        local g2 = { pos = { x = -100, y = -200, z = 126 }, dir = { x = -c.fx, y = -c.fy, z = 0 },
            width = c.w, height = c.h, depth = c.d }

        for _, collide in ipairs({ false, true }) do
            local label = c.name .. (collide and " solid" or " ghost")
            local runner, state, liveObjects = makeClientHarness()
            local session = makeSession("sess-" .. label:gsub("%s", "_"), "PLAY", { g1, g2 })
            session.settings.goalCollision = collide
            expect(label .. " builds", runner.ensureGoalCages(session) == true)
            assertStrictOpaqueGoals(label, state, liveObjects, c.h == 3, collide)
            expect(label .. " reloadCollision calls on build",
                state.reloadCollisionCalls == (collide and 1 or 0), state.reloadCollisionCalls)

            local info = runner.getGoalCageInfo()
            for team = 1, 2 do
                local prefix = info.goals[team].prefix
                local tf = team == 1 and 1 or -1
                local rear = state.sceneByName[prefix .. "_net_rear_0_0"]
                local sideL = state.sceneByName[prefix .. "_net_side_l_0_0"]
                local sideR = state.sceneByName[prefix .. "_net_side_r_0_0"]
                local roof = state.sceneByName[prefix .. "_net_roof_0_0"]
                expect(label .. " t" .. team .. " rear/side/roof nets exist",
                    rear and sideL and sideR and roof)
                if rear and sideL and sideR and roof then
                    -- Live raycasts hit from local -X toward +X: all four walls need -X inside.
                    local ax, ay, az = quatRotateVec(rear._rot, 1, 0, 0)
                    expect(label .. " rear net +X points outward",
                        approx(ax, -tf * nfx) and approx(ay, -tf * nfy) and approx(az, 0))
                    local bx, by, bz = quatRotateVec(rear._rot, 0, 1, 0)
                    expect(label .. " rear net spans goal width",
                        approx(math.abs(bx * rx + by * ry), 1) and approx(bz, 0))
                    local lx, ly, lz = quatRotateVec(sideL._rot, 1, 0, 0)
                    local rxn, ryn, rzn = quatRotateVec(sideR._rot, 1, 0, 0)
                    expect(label .. " both side nets +X point outward",
                        approx(lx, -tf * rx) and approx(ly, -tf * ry) and approx(lz, 0)
                        and approx(rxn, tf * rx) and approx(ryn, tf * ry) and approx(rzn, 0))
                    local sx, sy, sz = quatRotateVec(sideL._rot, 0, 1, 0)
                    expect(label .. " side net spans goal depth",
                        approx(sx, -tf * nfx) and approx(sy, -tf * nfy) and approx(sz, 0))
                    local tx, ty, tz = quatRotateVec(roof._rot, 1, 0, 0)
                    expect(label .. " roof net +X points up/outward", approx(tx, 0) and approx(ty, 0)
                        and approx(tz, 1))
                    local ux, uy, uz = quatRotateVec(roof._rot, 0, 1, 0)
                    expect(label .. " roof net spans depth", approx(ux, tf * nfx) and approx(uy, tf * nfy) and approx(uz, 0))
                end
                local canopy = state.sceneByName[prefix .. "_team_canopy_0"]
                expect(label .. " t" .. team .. " team colour canopy",
                    canopy ~= nil and canopy._fields.shapeName == CANOPY[team],
                    canopy and canopy._fields.shapeName)
                expect(label .. " t" .. team .. " canopy never collides",
                    canopy ~= nil and canopy._fields.collisionType == "None")
                local barrier = state.sceneByName[prefix .. "_bar_l"]
                expect(label .. " t" .. team .. " barrier collision",
                    barrier._fields.collisionType == (collide and "Collision Mesh" or "None"))
                local net = state.sceneByName[prefix .. "_net_rear_0_0"]
                expect(label .. " t" .. team .. " net collision",
                    net._fields.collisionType == (collide and "Visible Mesh Final" or "None"))
                local post = state.sceneByName[prefix .. "_fl_t1"]
                expect(label .. " t" .. team .. " post collision",
                    post._fields.collisionType == (collide and "Visible Mesh Final" or "None"))
                local postR = state.sceneByName[prefix .. "_fr_t1"]
                local crossbar = state.sceneByName[prefix .. "_beam_front_top_0"]
                expect(label .. " t" .. team .. " right post and crossbar collision",
                    postR and crossbar and postR._fields.collisionType == (collide and "Visible Mesh Final" or "None")
                    and crossbar._fields.collisionType == (collide and "Visible Mesh Final" or "None"))
                for _, light in ipairs({ state.sceneByName[prefix .. "_light_l"] }) do
                    expect(label .. " light has no collisionType", light._fields.collisionType == nil)
                end
            end
            expect(label .. " team canopies use different shapes",
                CANOPY[1] ~= CANOPY[2])

            -- front opening stays free : nets sit behind the front posts / above the crossbars
            local parts = runner.buildGoalCageParts(g1, 1)
            local netCount = 0
            local rearRows = {}
            for _, part in ipairs(parts) do
                if part.tag:match("^net_") then
                    netCount = netCount + 1
                    if part.tag:match("^net_rear") then
                        expect(label .. " rear net at back plane", approx(part.u, -c.d))
                        if part.tag:match("^net_rear_0_") then
                            rearRows[#rearRows + 1] = part
                        end
                    elseif part.tag:match("^net_side") then
                        expect(label .. " side net behind front posts",
                            part.u + 0.5 * part.sy * 3.96 <= -0.2 + 1e-3)
                        expect(label .. " side net reaches rear without overshoot",
                            part.u - 0.5 * part.sy * 3.96 >= -c.d - 1e-3)
                    else
                        expect(label .. " roof net above opening", part.w >= c.h)
                        expect(label .. " roof net behind front posts",
                            part.u + 0.5 * part.sy * 3.96 <= -0.2 + 1e-3)
                        expect(label .. " roof net reaches rear without overshoot",
                            part.u - 0.5 * part.sy * 3.96 >= -c.d - 1e-3)
                        local roofMinV = part.v - 1.17 * part.sz
                        local roofMaxV = part.v + 0.11 * part.sz
                        expect(label .. " roof tile stays within goal width",
                            roofMinV >= -c.w * 0.5 - 1e-3 and roofMaxV <= c.w * 0.5 + 1e-3)
                    end
                elseif part.tag:match("^team_canopy") then
                    expect(label .. " canopy bottom above crossbar top",
                        part.w + 1.94 * part.sz >= c.h + 0.4)
                end
            end
            expect(label .. " has netting parts", netCount > 0)
            table.sort(rearRows, function(a, b) return a.w < b.w end)
            expect(label .. " has multiple rear net rows", #rearRows >= 2)
            for row = 1, #rearRows - 1 do
                local currentTop = rearRows[row].w + 1.17 * rearRows[row].sz
                local nextBottom = rearRows[row + 1].w - 0.11 * rearRows[row + 1].sz
                expect(label .. " rear net rows overlap", currentTop > nextBottom + 0.05)
            end

            -- cached COUNTDOWN -> PLAY adds no extra reload; clear reloads once only if solid
            local cached = makeSession("sess-cache-" .. label:gsub("%s", "_"), "PLAY", { g1, g2 })
            cached.settings.goalCollision = collide
            local countdown = makeSession("sess-cache-" .. label:gsub("%s", "_"), "COUNTDOWN", { g1, g2 })
            countdown.settings.goalCollision = collide
            runner.onSessionUpdate(countdown)
            local afterCountdown = state.reloadCollisionCalls
            runner.onSessionUpdate(cached)
            expect(label .. " cached COUNTDOWN->PLAY adds 0 reloads",
                state.reloadCollisionCalls == afterCountdown)
            local beforeClear = state.reloadCollisionCalls
            runner.clearGoalCages()
            expect(label .. " clear reload count",
                state.reloadCollisionCalls - beforeClear == (collide and 1 or 0))
            runner.clearGoalCages()
            expect(label .. " second clear adds no reload",
                state.reloadCollisionCalls - beforeClear == (collide and 1 or 0))
            expect(label .. " clear leaves 0 objects", #liveObjects(nil) == 0)
        end
    end

    -- rebuilding solid -> ghost reloads exactly once to drop the old collision
    do
        local runner, state, liveObjects = makeClientHarness()
        local goals = {
            { pos = { x = 10, y = 0, z = 0 }, dir = { x = -1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
        }
        local solid = makeSession("s-rebuild", "PLAY", goals)
        solid.settings.goalCollision = true
        runner.ensureGoalCages(solid)
        expect("solid build reloads once", state.reloadCollisionCalls == 1)
        local ghost = makeSession("s-rebuild", "PLAY", goals)
        ghost.settings.goalCollision = false
        runner.ensureGoalCages(ghost)
        expect("solid -> ghost rebuild reloads once more", state.reloadCollisionCalls == 2)
        for _, obj in ipairs(liveObjects("TSStatic")) do
            expect("ghost rebuild collisionType None", obj._fields.collisionType == "None")
        end
        runner.onServerLeave()
        expect("clearing ghost cages adds no reload", state.reloadCollisionCalls == 2)
    end

    -- non-boolean settings never enable collision
    do
        local runner, state = makeClientHarness()
        local goals = {
            { pos = { x = 0, y = 0, z = 0 }, dir = { x = 0, y = 1, z = 0 }, width = 8, height = 3, depth = 2 },
        }
        local s = makeSession("s-nonbool", "PLAY", goals)
        s.settings.goalCollision = "true"
        runner.ensureGoalCages(s)
        expect("string goalCollision keeps collision off", state.reloadCollisionCalls == 0)
    end
end

-- 4c. Review fixes : setPosRot false, PointLight setField throw, uphill ground not clamped
do
    local g = {
        { pos = { x = 0, y = 0, z = 0 }, dir = { x = 0, y = 1, z = 0 }, width = 8, height = 3, depth = 2 },
    }
    local s = makeSession("s-review", "PLAY", g)

    do
        local runner, state, liveObjects = makeClientHarness()
        state.failSetPosRotReturnsFalse = true
        expect("TSStatic setPosRot false fails the build", runner.ensureGoalCages(s) == false)
        expect("TSStatic setPosRot false deletes the part", state.createdObjects[1]._deleted == true)
        expect("TSStatic setPosRot false leaks 0 objects", #liveObjects(nil) == 0)
    end

    do
        local runner, state, liveObjects = makeClientHarness()
        state.failSetFieldKey = "radius"
        state.failSetFieldClass = "PointLight"
        expect("PointLight setField throw still builds the cage", runner.ensureGoalCages(s) == true)
        expect("PointLight setField throw registers 0 lights", #liveObjects("PointLight") == 0)
        local deleted, registered = 0, 0
        for _, obj in ipairs(state.createdObjects) do
            if obj._class == "PointLight" then
                if obj._deleted then deleted = deleted + 1 end
                if obj._registered then registered = registered + 1 end
            end
        end
        expect("PointLight setField throw deletes both unregistered lights directly",
            deleted == 2 and registered == 0, deleted .. "/" .. registered)
    end

    do
        -- ground 1.5 m higher than the centre at the right post (uphill across the goal width)
        local runner, state = makeClientHarness()
        state.groundDelta = function(pt)
            if pt.x > 1 then return pt.z - 10 + 1.5 end
            return pt.z - 10
        end
        local uphill = {
            { pos = { x = 0, y = 0, z = 0 }, dir = { x = 0, y = 1, z = 0 }, width = 8, height = 3, depth = 2 },
        }
        runner.ensureGoalCages(makeSession("s-uphill", "PLAY", uphill))
        local info = runner.getGoalCageInfo()
        local prefix = info.goals[1].prefix
        local fr = state.sceneByName[prefix .. "_fr_t1"]
        local fl = state.sceneByName[prefix .. "_fl_t1"]
        expect("uphill post starts higher (not clamped to base)",
            fr ~= nil and fl ~= nil and fr._pos.z > fl._pos.z + 1.0,
            fr and fl and (fr._pos.z .. " vs " .. fl._pos.z))
        local parts = runner.buildGoalCageParts(uphill[1], 1, { bar_l = 4, bar_r = 4 })
        for _, part in ipairs(parts) do
            if part.tag == "bar_l" or part.tag == "bar_r" then
                expect("uphill " .. part.tag .. " keeps positive ground rise", approx(part.w, 4))
            end
        end
    end
end

-- 5. Server chatFootball / footballStart misleading startFailed regression
do
    local function newTable()
        local methods = {}
        function methods.find(self, pred)
            for _, v in pairs(self._map) do
                if pred(v) then return v end
            end
        end
        function methods.length(self)
            local n = 0
            for _ in pairs(self._map) do n = n + 1 end
            return n
        end
        function methods.keys(self)
            local out = {}
            for k in pairs(self._map) do out[#out + 1] = k end
            return out
        end
        function methods.forEach(self, fn)
            for k, v in pairs(self._map) do fn(v, k) end
        end
        function methods.map(self, fn)
            local out = newTable()
            for k, v in pairs(self._map) do out[k] = fn(v, k) end
            return out
        end
        function methods.values(self)
            local out = {}
            for _, v in pairs(self._map) do out[#out + 1] = v end
            return out
        end
        return setmetatable({ _map = {} }, {
            __index = function(self, k) return methods[k] or self._map[k] end,
            __newindex = function(self, k, v) self._map[k] = v end,
        })
    end

    local function loadGrid(opts)
        local toasts = {}
        local replies = {}
        local chatHandler
        local env = setmetatable({}, { __index = _G })
        env.Table = newTable
        env.table = setmetatable({}, { __index = table })
        env.table.deepcopy = function(v)
            if type(v) ~= "table" then return v end
            local out = {}
            for k, val in pairs(v) do out[k] = env.table.deepcopy(val) end
            return out
        end
        env.table.clone = env.table.deepcopy
        env.math = setmetatable({ clamp = function(v, lo, hi) return math.max(lo, math.min(hi, v)) end },
            { __index = math })
        env.UUID = function() return "sess-1" end
        env.GetCurrentTime = function() return 100 end
        env.LogInfo, env.LogWarn, env.LogError = function() end, function() end, function() end
        env.communications_rx = { addHandler = function() end }
        env.communications_tx = {
            ALL_PLAYERS = -1,
            sendToPlayer = function(_, kind, a, b)
                if kind == "toast" then toasts[#toasts + 1] = { level = a, msg = b } end
                return true -- truthy return proves footballStart still explicitly returns nil
            end,
            sendToPlayers = function() end,
        }
        env.services_chatCommands = {
            addCommand = function(name, _, fn)
                if name == "football" then chatHandler = fn end
            end,
        }
        env.services_chat = {
            COLORS = { ERROR = "error" },
            directSend = function(_, msg) replies[#replies + 1] = msg end,
        }
        env.services_identity = { getIdentityKey = function() return nil end }
        env.services_lang = { get = function(k) return k end }
        env.services_permissions = { isStaff = function() return true end }
        env.services_crews = { pullIn = function() end }
        env.services_escortGrid = {
            findSessionByParticipant = function() return opts.inEscort and {} or nil end,
        }
        env.services_avalancheGrid = {
            findSessionByParticipant = function() return opts.inAvalanche and {} or nil end,
            conflictsWithArenaBounds = function() return opts.avalancheOverlap == true end,
        }
        env.services_vehiclePresets = {
            getById = function()
                if opts.noPreset then return nil end
                return { entries = { { model = "etk800" } } }
            end,
        }
        env.utils_activityBounds = {
            overlaps = function() return opts.arenaOverlap == true end,
            fromOrientedBox = function(b) return b end,
        }
        env.utils_async = { delayTask = function() end, removeTask = function() end }
        env.services_football = {
            sanitizeDefaults = opts.realSanitize or function(d) return d or {} end,
            getArena = function()
                if opts.missingArena then return nil end
                return {
                    id = 1, enabled = true, ballModel = "ball",
                    ballSpawn = { pos = { x = 0, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 } },
                    goals = {
                        { pos = { x = 10, y = 0, z = 0 }, dir = { x = -1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
                        { pos = { x = -10, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 }, width = 8, height = 3, depth = 2 },
                    },
                    teamSpawns = {
                        { { pos = { x = 5, y = 0, z = 0 }, dir = { x = -1, y = 0, z = 0 } } },
                        { { pos = { x = -5, y = 0, z = 0 }, dir = { x = 1, y = 0, z = 0 } } },
                    },
                    vehiclePresetId = 1,
                    bounds = not opts.noBounds and { center = { x = 0, y = 0, z = 0 }, width = 20, length = 20, height = 10, yaw = 0 } or nil,
                    defaults = opts.arenaDefaults or {},
                }
            end,
        }
        local chunk, err = loadfile("BeamJoyServer/services/footballGrid.lua")
        assert(chunk, err)
        setfenv(chunk, env)
        local grid = chunk()
        grid.onInit()
        return grid, chatHandler, toasts, replies
    end

    local ctxt = { senderID = 0, sender = { playerName = "admin", lang = "en-US" }, time = 100 }
    local toastCases = {
        { name = "Avalanche session", opts = { inAvalanche = true }, reason = "inAvalancheSession", toast = "Avalanche" },
        { name = "Escort session", opts = { inEscort = true }, reason = "inEscortSession", toast = "Escort" },
        { name = "Arena overlap", opts = { avalancheOverlap = true }, reason = "arenaOverlap", toast = "overlaps" },
        { name = "Arena unknown bounds", opts = { avalancheOverlap = true, noBounds = true }, reason = "arenaUnknownBounds", toast = "unknown boundaries" },
        { name = "Missing preset", opts = { noPreset = true }, reason = "missingVehiclePreset", toast = "preset" },
    }
    for _, tc in ipairs(toastCases) do
        local grid, chat, toasts, replies = loadGrid(tc.opts)
        local sid, reason = grid.footballStart(ctxt, 1)
        expect(tc.name .. " footballStart returns nil + reason", sid == nil and reason == tc.reason,
            tostring(sid) .. "," .. tostring(reason))
        toasts[1] = nil
        chat(ctxt, { "debug", "start", "1" })
        expect(tc.name .. " chatFootball shows specific toast",
            #toasts == 1 and tostring(toasts[1].msg):find(tc.toast, 1, true) ~= nil)
        expect(tc.name .. " chatFootball suppresses misleading startFailed", #replies == 0, replies[1])
    end

    do
        local grid, chat, toasts, replies = loadGrid({ missingArena = true })
        local sid, reason = grid.footballStart(ctxt, 99)
        expect("Missing arena footballStart returns nil", sid == nil and reason == nil)
        chat(ctxt, { "debug", "start", "99" })
        expect("Missing arena chatFootball still reports startFailed",
            #toasts == 0 and #replies == 1 and replies[1] == "chat.command.football.debug.startFailed")
    end

    -- goalCollision : boolean only, default false, arena default overridable per match
    do
        local fenv = setmetatable({}, { __index = _G })
        fenv.math = setmetatable({ clamp = function(v, lo, hi) return math.max(lo, math.min(hi, v)) end },
            { __index = math })
        local fchunk, ferr = loadfile("BeamJoyServer/services/football.lua")
        assert(fchunk, ferr)
        setfenv(fchunk, fenv)
        local football = fchunk()
        local grid = loadGrid({ noPreset = true, realSanitize = football.sanitizeDefaults })
        local function settingsFor(defaults, overrides)
            return grid.buildSettings({ defaults = defaults, vehiclePresetId = 1 }, overrides)
        end
        expect("goalCollision defaults to false", settingsFor({}, nil).goalCollision == false)
        expect("arena default goalCollision=true is kept", settingsFor({ goalCollision = true }, {}).goalCollision == true)
        expect("non-boolean arena default is false", settingsFor({ goalCollision = "true" }, {}).goalCollision == false
            and settingsFor({ goalCollision = 1 }, {}).goalCollision == false)
        expect("override true enables goalCollision", settingsFor({}, { goalCollision = true }).goalCollision == true)
        expect("override false beats arena default true",
            settingsFor({ goalCollision = true }, { goalCollision = false }).goalCollision == false)
        expect("string override is ignored", settingsFor({}, { goalCollision = "true" }).goalCollision == false)
        expect("numeric override is ignored", settingsFor({}, { goalCollision = 1 }).goalCollision == false)
        expect("string override keeps boolean arena default",
            settingsFor({ goalCollision = true }, { goalCollision = "no" }).goalCollision == true)
        expect("goalCollision is always a boolean", type(settingsFor({}, { goalCollision = {} }).goalCollision) == "boolean")
        local actualGrid = loadGrid({ realSanitize = football.sanitizeDefaults, arenaDefaults = { goalCollision = true } })
        local sid = actualGrid.footballStart(ctxt, 1)
        expect("footballStart inherits arena goalCollision", sid ~= nil and actualGrid.sessions[sid].settings.goalCollision == true)
        local debugGrid, debugStart = loadGrid({ realSanitize = football.sanitizeDefaults,
            arenaDefaults = { goalCollision = true } })
        debugStart(ctxt, { "debug", "start", "1" })
        local debugSession = debugGrid.sessions["sess-1"]
        expect("solo debug start inherits solid arena goal", debugSession ~= nil
            and debugSession.settings.goalCollision == true and debugSession.debugSolo == true)
    end
end

if failures > 0 then
    error(string.format("%d/%d football goals checks failed", failures, checks))
end
print(string.format("OK: %d football goals checks passed", checks))
