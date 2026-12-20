-- Regression tests for BeamJoyClient avalancheMarkers.lua visual finish arch.
-- Strictly enforces the BeamNG 0.40 non-collidable TSStatic contract (no ProceduralMesh,
-- no leaked custom Material objects).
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

-- Minimal BeamNG scene mocks
local sceneByName = {}
local createdObjects = {}
local reloadCollisionCalls = 0
local failCreateClass = nil
local failAfterN = nil
local createdCountByClass = {}
local failRegisterClass = nil
local failSetFieldKey = nil

vec3 = function(x, y, z)
    return { x = x, y = y, z = z }
end

be = {
    reloadCollision = function()
        reloadCollisionCalls = reloadCollisionCalls + 1
        return true
    end,
}

local function makeMissionGroup()
    local g = { objects = {} }
    function g:addObject(obj)
        self.objects[#self.objects + 1] = obj
    end
    return g
end

local missionGroup = makeMissionGroup()
scenetree = {
    findObject = function(name)
        if name == "MissionGroup" then return missionGroup end
        return sceneByName[name]
    end,
}

simObjectExists = function(obj)
    return obj ~= nil and obj._deleted ~= true and obj._registered == true
end

createObject = function(className)
    createdCountByClass[className] = (createdCountByClass[className] or 0) + 1
    if failCreateClass == className then
        if failAfterN == nil or createdCountByClass[className] >= failAfterN then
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
        useInstanceRenderData = false,
        scale = nil,
    }
    function obj:setField(k, idx, v)
        if failSetFieldKey == k then
            error("mock setField failure for " .. tostring(k))
        end
        self._fields[k] = v
    end
    function obj:registerObject(name)
        if failRegisterClass == self._class then return false end
        self._name = name
        self._registered = true
        if name and name ~= "" then
            sceneByName[name] = self
        end
        return true
    end
    function obj:setPosition(pos)
        self._pos = pos
    end
    function obj:setPosRot(x, y, z, qx, qy, qz, qw)
        self._pos = { x = x, y = y, z = z }
        self._rot = { x = qx, y = qy, z = qz, w = qw }
    end
    function obj:delete()
        self._deleted = true
        if self._name and sceneByName[self._name] == self then
            sceneByName[self._name] = nil
        end
    end
    createdObjects[#createdObjects + 1] = obj
    return obj
end

local function liveSceneObjects(className)
    local out = {}
    for _, obj in ipairs(createdObjects) do
        if (className == nil or obj._class == className) and simObjectExists(obj) then
            out[#out + 1] = obj
        end
    end
    return out
end

local function resetMocks()
    sceneByName = {}
    createdObjects = {}
    missionGroup = makeMissionGroup()
    reloadCollisionCalls = 0
    failCreateClass = nil
    failAfterN = nil
    createdCountByClass = {}
    failRegisterClass = nil
    failSetFieldKey = nil
end

local function assertStrictNonCollidable(label)
    expect(label .. " creates 0 ProceduralMesh", #liveSceneObjects("ProceduralMesh") == 0)
    expect(label .. " creates 0 custom Material", #liveSceneObjects("Material") == 0)
    local statics = liveSceneObjects("TSStatic")
    expect(label .. " creates TSStatic parts", #statics > 0)
    for _, obj in ipairs(statics) do
        expect(label .. " TSStatic shapeName",
            obj._fields.shapeName == "art/shapes/interface/track_editor_marker.dae")
        expect(label .. " TSStatic collisionType None", obj._fields.collisionType == "None")
        expect(label .. " TSStatic decalType None", obj._fields.decalType == "None")
        expect(label .. " TSStatic canSave false", obj.canSave == false)
        expect(label .. " TSStatic useInstanceRenderData", obj.useInstanceRenderData == true)
        expect(label .. " TSStatic instanceColor set", type(obj._fields.instanceColor) == "string")
        expect(label .. " TSStatic scale valid",
            obj.scale ~= nil and obj.scale.x > 0 and obj.scale.y > 0 and obj.scale.z > 0)
    end
    for _, l in ipairs(liveSceneObjects("PointLight")) do
        expect(label .. " PointLight canSave false", l.canSave == false)
        expect(label .. " PointLight castShadows false", l._fields.castShadows == "false")
    end
end

local markers = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/avalancheMarkers.lua")
markers.onInit()

-- 1. Bumps (straight north, offsetX = 0)
do
    resetMocks()
    local state = {
        sessionId = "sess-bumps",
        offsetX = 0,
        runtimeRoute = {
            trackId = "Bumps",
            sessionId = "sess-bumps",
            finish = { x = 200, y = 577, z = 450 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
            finishHeight = 6,
        },
    }
    markers.onBJAvalancheState(state)
    expect("Bumps visible", markers.visible == true)
    assertStrictNonCollidable("Bumps")
    expect("Bumps spawns 2 beacon lights", #liveSceneObjects("PointLight") == 2)
    expect("Bumps never reloads collision", reloadCollisionCalls == 0)

    local info = markers.lastBuildInfo
    expect("Bumps banner clearance >= 5.5m", info.bannerClearance >= 5.5, info.bannerClearance)
    expect("Bumps clear span > finishWidth", info.clearSpan > 20, info.clearSpan)
    expect("Bumps ground lift avoids z-fighting", info.groundLift >= 0.03 and info.groundLift <= 0.05, info.groundLift)
    expect("Bumps checker has 2 rows", info.checkerRows == 2)
    expect("Bumps yaw is 0 for north heading", approx(info.yaw, 0))

    -- Left/right lights align perpendicular to forward (0,1) -> along X axis
    local lights = liveSceneObjects("PointLight")
    expect("Bumps lights symmetric on X",
        approx(lights[1]._pos.y, 577) and approx(lights[2]._pos.y, 577)
            and approx((lights[1]._pos.x + lights[2]._pos.x) * 0.5, 200))

    -- Verify unique names and no duplicates on arena 2 (offsetX = 2600)
    local prefixArena0 = markers.activeNamePrefix
    markers.onBJAvalancheState({
        sessionId = "sess-bumps",
        offsetX = 2600,
        runtimeRoute = {
            trackId = "Bumps",
            sessionId = "sess-bumps",
            finish = { x = 2800, y = 577, z = 450 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
            finishHeight = 6,
        },
    })
    expect("Arena 2600 unique name prefix", markers.activeNamePrefix ~= prefixArena0,
        tostring(prefixArena0) .. " vs " .. tostring(markers.activeNamePrefix))
    local lights2 = liveSceneObjects("PointLight")
    expect("Arena 2600 cleans old lights (no duplicates)", #lights2 == 2)
    expect("Arena 2600 lights centered at x=2800",
        approx((lights2[1]._pos.x + lights2[2]._pos.x) * 0.5, 2800))

    -- Cleanup on Leave leaves ZERO live objects of ANY class (including Materials!)
    markers.onServerLeave()
    expect("Leave clears visibility", markers.visible == false)
    expect("Leave leaves 0 live objects of any class", #liveSceneObjects(nil) == 0)
end

-- 2. Straight Up (rotated matrix!)
do
    resetMocks()
    local fx, fy = -0.228, -0.974
    local flen = math.sqrt(fx * fx + fy * fy)
    local nfx, nfy = fx / flen, fy / flen
    markers.onBJAvalancheState({
        sessionId = "sess-straight",
        offsetX = 0,
        runtimeRoute = {
            trackId = "Straight Up",
            sessionId = "sess-straight",
            finish = { x = 60.53, y = -130.65, z = 838.57 },
            forward = { x = fx, y = fy },
            finishWidth = 20,
            finishHeight = 6,
        },
    })
    expect("Straight Up visible", markers.visible == true)
    assertStrictNonCollidable("Straight Up")

    -- Check rotated quaternion maps local +Y (0,1) onto normalized forward (nfx, nfy)
    local sample = liveSceneObjects("TSStatic")[1]
    local qz, qw = sample._rot.z, sample._rot.w
    local rotY_x = -2 * qz * qw
    local rotY_y = 1 - 2 * qz * qz
    expect("Straight Up quaternion aligns +Y to forward",
        approx(rotY_x, nfx, 1e-3) and approx(rotY_y, nfy, 1e-3))

    local lights = liveSceneObjects("PointLight")
    local dx = lights[2]._pos.x - lights[1]._pos.x
    local dy = lights[2]._pos.y - lights[1]._pos.y
    local dot = dx * nfx + dy * nfy
    expect("Straight Up lights orthogonal to forward", math.abs(dot) < 1e-3, dot)
    local span = math.sqrt(dx * dx + dy * dy)
    expect("Straight Up light span > finishWidth", span > 20, span)

    -- Cleanup on map change leaves ZERO live objects of ANY class
    markers.onClientEndMission()
    expect("ClientEndMission leaves 0 live objects", #liveSceneObjects(nil) == 0)
    expect("ClientEndMission sets invisible", markers.visible == false)
end

-- 3. Fail-safe: partial TSStatic failure cleans up ALL already-created parts
do
    resetMocks()
    failCreateClass = "TSStatic"
    failAfterN = 5
    local ok = pcall(markers.onBJAvalancheState, {
        sessionId = "sess-partial-fail",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 0, y = 0, z = 0 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
        },
    })
    expect("Partial TSStatic failure is fail-safe", ok == true)
    expect("Partial TSStatic failure leaves invisible", markers.visible == false)
    expect("Partial TSStatic failure leaks 0 objects", #liveSceneObjects(nil) == 0)
end

-- 4. Fail-safe: PointLight failure still shows non-collidable TSStatic arch
do
    resetMocks()
    failCreateClass = "PointLight"
    markers.onBJAvalancheState({
        sessionId = "sess-light-fail",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 10, y = 20, z = 30 },
            forward = { x = 1, y = 0 },
            finishWidth = 18,
        },
    })
    expect("PointLight failure still shows arch",
        markers.visible == true and #liveSceneObjects("TSStatic") > 0 and #liveSceneObjects("PointLight") == 0)
    markers.onExtensionUnloaded()
    expect("ExtensionUnloaded leaves 0 live objects",
        markers.visible == false and #liveSceneObjects(nil) == 0)
end

-- 5. Nil route clears everything cleanly
do
    resetMocks()
    markers.onBJAvalancheState({
        sessionId = "sess-clear",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 0, y = 0, z = 0 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
        },
    })
    expect("Active before clear", markers.visible == true)
    markers.onBJAvalancheState({ sessionId = "sess-clear", runtimeRoute = nil })
    expect("Nil route leaves 0 live objects",
        markers.visible == false and #liveSceneObjects(nil) == 0)
end

-- 6. Edge-case: setField exception BEFORE registerObject deletes the created TSStatic
do
    resetMocks()
    failSetFieldKey = "collisionType"
    local ok = pcall(markers.onBJAvalancheState, {
        sessionId = "sess-setfield-fail",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 0, y = 0, z = 0 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
        },
    })
    expect("setField failure is fail-safe", ok == true)
    expect("setField failure leaves invisible", markers.visible == false)
    expect("setField failure created a TSStatic", #createdObjects == 1)
    expect("setField failure deleted the unregistered TSStatic", createdObjects[1]._deleted == true)
    expect("setField failure leaves 0 live objects", #liveSceneObjects(nil) == 0)
end

-- 7. Edge-case: invalid route (finishWidth = 0) after valid route clears previous arch
do
    resetMocks()
    markers.onBJAvalancheState({
        sessionId = "sess-invalid",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 0, y = 0, z = 0 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
        },
    })
    expect("Valid route visible before invalid update", markers.visible == true and #liveSceneObjects(nil) > 0)
    markers.onBJAvalancheState({
        sessionId = "sess-invalid",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 0, y = 0, z = 0 },
            forward = { x = 0, y = 1 },
            finishWidth = 0,
        },
    })
    expect("finishWidth=0 hides previous arch",
        markers.visible == false and #liveSceneObjects(nil) == 0)
end

if failures > 0 then
    error(string.format("%d/%d avalanche markers checks failed", failures, checks))
end
print(string.format("OK: %d avalanche markers checks passed", checks))
