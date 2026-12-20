-- Regression tests for BeamJoyClient avalancheMarkers.lua visual finish gantry.
-- Enforces real opaque global BeamNG 0.40 TSStatic assets (no track_editor_marker,
-- no ProceduralMesh, no leaked custom Material objects), exact clearances, and fail-safe cleanup.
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
    ["art/shapes/race/sign_finish.dae"] = true,
    ["art/shapes/race/rally/rally_assets/s_rally_signboard_finish.dae"] = true,
    ["art/shapes/race/s_concrete_race_barrier.dae"] = true,
}

-- Minimal BeamNG scene mocks
local sceneByName = {}
local createdObjects = {}
local reloadCollisionCalls = 0
local failCreateClass = nil
local failAfterN = nil
local createdCountByClass = {}
local failRegisterClass = nil
local failSetFieldKey = nil
local failSetPosRotAfterN = nil
local setPosRotCalls = 0
local failSetPositionClass = nil
local failSetPositionReturnsFalse = false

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
        if failSetPositionClass == self._class then
            if failSetPositionReturnsFalse then return false end
            error("mock setPosition failure for " .. tostring(self._class))
        end
        self._pos = pos
    end
    function obj:setPosRot(x, y, z, qx, qy, qz, qw)
        setPosRotCalls = setPosRotCalls + 1
        if failSetPosRotAfterN ~= nil and setPosRotCalls >= failSetPosRotAfterN then
            error("mock setPosRot failure")
        end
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
    failSetPosRotAfterN = nil
    setPosRotCalls = 0
    failSetPositionClass = nil
    failSetPositionReturnsFalse = false
end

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

local function assertStrictOpaqueGantry(label)
    expect(label .. " creates 0 ProceduralMesh", #liveSceneObjects("ProceduralMesh") == 0)
    expect(label .. " creates 0 custom Material", #liveSceneObjects("Material") == 0)
    local statics = liveSceneObjects("TSStatic")
    expect(label .. " creates TSStatic parts", #statics > 0)
    local seenShapes = {}
    for _, obj in ipairs(statics) do
        local shape = obj._fields.shapeName
        expect(label .. " TSStatic uses allowed opaque global shape",
            ALLOWED_SHAPES[shape] == true, shape)
        expect(label .. " TSStatic never uses track_editor_marker",
            shape ~= "art/shapes/interface/track_editor_marker.dae", shape)
        seenShapes[shape] = true
        expect(label .. " TSStatic collisionType None", obj._fields.collisionType == "None")
        expect(label .. " TSStatic decalType None", obj._fields.decalType == "None")
        expect(label .. " TSStatic canSave false", obj.canSave == false)
        expect(label .. " TSStatic no instanceColor override", obj._fields.instanceColor == nil)
        expect(label .. " TSStatic scale valid",
            obj.scale ~= nil and obj.scale.x > 0 and obj.scale.y > 0 and obj.scale.z > 0)
    end
    for shape in pairs(ALLOWED_SHAPES) do
        expect(label .. " uses " .. shape, seenShapes[shape] == true)
    end
    for _, l in ipairs(liveSceneObjects("PointLight")) do
        expect(label .. " PointLight canSave false", l.canSave == false)
        expect(label .. " PointLight castShadows false", l._fields.castShadows == "false")
    end
end

local function assertGroundPartsOutsideLane(label, finishWidth)
    local parts = markers_ref.buildArchParts(finishWidth)
    local halfWidth = finishWidth * 0.5
    for _, part in ipairs(parts) do
        local isOverhead = part.tag:match("^beam_") or part.tag:match("^sign_bay_")
        if not isOverhead then
            local innerAbsV
            if part.shape == "art/shapes/race/rally/rally_assets/s_trusssystem_01.dae"
                or part.shape == "art/shapes/race/rally/rally_assets/s_trusssystem_03.dae" then
                innerAbsV = math.abs(part.v) - 0.2 * part.sx
            elseif part.shape == "art/shapes/race/s_concrete_race_barrier.dae" then
                -- rotated 90 deg so local Y (half-thickness 0.377 m) spans across track right
                innerAbsV = math.abs(part.v) - 0.377 * part.sy
            elseif part.shape == "art/shapes/race/sign_finish.dae" then
                innerAbsV = math.abs(part.v) - 0.30 * part.sx
            elseif part.shape == "art/shapes/race/rally/rally_assets/s_rally_signboard_finish.dae" then
                innerAbsV = math.abs(part.v) - 0.312 * part.sx
            else
                innerAbsV = math.abs(part.v)
            end
            expect(label .. " ground part " .. part.tag .. " outside lane",
                innerAbsV > halfWidth + 0.25, string.format("inner=%.3f half=%.3f", innerAbsV, halfWidth))
        end
    end
end

local markers = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/avalancheMarkers.lua")
markers_ref = markers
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
    assertStrictOpaqueGantry("Bumps")
    assertGroundPartsOutsideLane("Bumps", 20)
    expect("Bumps spawns 2 beacon lights", #liveSceneObjects("PointLight") == 2)
    expect("Bumps never reloads collision", reloadCollisionCalls == 0)

    local info = markers.lastBuildInfo
    expect("Bumps banner clearance >= 5.5m", info.bannerClearance >= 5.5, info.bannerClearance)
    expect("Bumps clear span > finishWidth", info.clearSpan > 20, info.clearSpan)
    expect("Bumps overhead sign count >= 8", info.overheadSignCount >= 8, info.overheadSignCount)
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

-- 2. Straight Up (rotated matrix + horizontal beam & barrier orientation checks!)
do
    resetMocks()
    local fx, fy = -0.228, -0.974
    local flen = math.sqrt(fx * fx + fy * fy)
    local nfx, nfy = fx / flen, fy / flen
    local rx, ry = nfy, -nfx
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
    assertStrictOpaqueGantry("Straight Up")
    assertGroundPartsOutsideLane("Straight Up", 12)
    assertGroundPartsOutsideLane("Straight Up narrow", 20)
    assertGroundPartsOutsideLane("Straight Up wide", 28)

    local tower = sceneByName[markers.activeNamePrefix .. "_pl_t1"]
    expect("Straight Up tower exists", tower ~= nil)
    local yx, yy, yz = quatRotateVec(tower._rot, 0, 1, 0)
    expect("Straight Up tower +Y aligns to forward",
        approx(yx, nfx, 1e-3) and approx(yy, nfy, 1e-3) and approx(yz, 0, 1e-3))

    local beam = sceneByName[markers.activeNamePrefix .. "_beam_lo_0"]
    expect("Straight Up lower beam exists", beam ~= nil)
    local bzx, bzy, bzz = quatRotateVec(beam._rot, 0, 0, 1)
    expect("Straight Up horizontal truss +Z aligns to track right",
        approx(bzx, rx, 1e-3) and approx(bzy, ry, 1e-3) and approx(bzz, 0, 1e-3))

    local barrier = sceneByName[markers.activeNamePrefix .. "_bar_l_1"]
    expect("Straight Up barrier exists", barrier ~= nil)
    local brx, bry, brz = quatRotateVec(barrier._rot, 1, 0, 0)
    expect("Straight Up barrier +X aligns along track forward",
        approx(brx, nfx, 1e-3) and approx(bry, nfy, 1e-3) and approx(brz, 0, 1e-3))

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

-- 4. Fail-safe: PointLight failure still shows non-collidable TSStatic gantry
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
    expect("PointLight failure still shows gantry",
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

-- 7. Edge-case: registerObject failure deletes the unregistered TSStatic and cleans up
do
    resetMocks()
    failRegisterClass = "TSStatic"
    local ok = pcall(markers.onBJAvalancheState, {
        sessionId = "sess-reg-fail",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 0, y = 0, z = 0 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
        },
    })
    expect("registerObject failure is fail-safe", ok == true)
    expect("registerObject failure leaves invisible", markers.visible == false)
    expect("registerObject failure deleted unregistered object", createdObjects[1]._deleted == true)
    expect("registerObject failure leaves 0 live objects", #liveSceneObjects(nil) == 0)
end

-- 8. Edge-case: setPosRot failure mid-build deletes ALL created objects
do
    resetMocks()
    failSetPosRotAfterN = 4
    local ok = pcall(markers.onBJAvalancheState, {
        sessionId = "sess-posrot-fail",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 0, y = 0, z = 0 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
        },
    })
    expect("setPosRot failure is fail-safe", ok == true)
    expect("setPosRot failure leaves invisible", markers.visible == false)
    expect("setPosRot failure leaves 0 live objects", #liveSceneObjects(nil) == 0)
end

-- 9. Edge-case: PointLight registerObject failure deletes unregistered lights even when simObjectExists is false
do
    resetMocks()
    failRegisterClass = "PointLight"
    local ok = pcall(markers.onBJAvalancheState, {
        sessionId = "sess-light-reg-fail",
        offsetX = 0,
        runtimeRoute = {
            finish = { x = 0, y = 0, z = 0 },
            forward = { x = 0, y = 1 },
            finishWidth = 20,
        },
    })
    expect("PointLight registerObject failure is fail-safe", ok == true)
    expect("PointLight registerObject failure still shows gantry",
        markers.visible == true and #liveSceneObjects("TSStatic") > 0 and #liveSceneObjects("PointLight") == 0)
    local createdLights = 0
    local deletedLights = 0
    for _, obj in ipairs(createdObjects) do
        if obj._class == "PointLight" then
            createdLights = createdLights + 1
            if obj._deleted == true then deletedLights = deletedLights + 1 end
        end
    end
    expect("PointLight registerObject failure attempted 2 lights", createdLights == 2, createdLights)
    expect("PointLight registerObject failure deleted both unregistered lights",
        deletedLights == 2, deletedLights)
    markers.clear()
    expect("PointLight registerObject cleanup leaves 0 live objects", #liveSceneObjects(nil) == 0)
end

-- 10. Edge-case: PointLight setPosition throw/false deletes registered lights (no mispositioned lights)
do
    for _, returnsFalse in ipairs({ false, true }) do
        resetMocks()
        failSetPositionClass = "PointLight"
        failSetPositionReturnsFalse = returnsFalse
        local tag = returnsFalse and "false" or "throw"
        local ok = pcall(markers.onBJAvalancheState, {
            sessionId = "sess-light-pos-" .. tag,
            offsetX = 0,
            runtimeRoute = {
                finish = { x = 0, y = 0, z = 0 },
                forward = { x = 0, y = 1 },
                finishWidth = 20,
            },
        })
        expect("PointLight setPosition " .. tag .. " is fail-safe", ok == true)
        expect("PointLight setPosition " .. tag .. " still shows gantry",
            markers.visible == true and #liveSceneObjects("TSStatic") > 0 and #liveSceneObjects("PointLight") == 0)
        local deletedLights = 0
        for _, obj in ipairs(createdObjects) do
            if obj._class == "PointLight" and obj._deleted == true then
                deletedLights = deletedLights + 1
            end
        end
        expect("PointLight setPosition " .. tag .. " deleted both registered lights",
            deletedLights == 2, deletedLights)
        markers.clear()
    end
end

-- 11. Edge-case: invalid route (finishWidth = 0) after valid route clears previous gantry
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
    expect("finishWidth=0 hides previous gantry",
        markers.visible == false and #liveSceneObjects(nil) == 0)
end

if failures > 0 then
    error(string.format("%d/%d avalanche markers checks failed", failures, checks))
end
print(string.format("OK: %d avalanche markers checks passed", checks))
