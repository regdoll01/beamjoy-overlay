-- SPDX-License-Identifier: GPL-3.0-only
package.path = "BeamJoyClient/lua/?.lua;" .. package.path

local function vec(x, y, z) return { x = x, y = y, z = z } end
local vectorMethods = {
    __index = {
        normalized = function(v)
            local length = math.sqrt(v.x ^ 2 + v.y ^ 2 + v.z ^ 2)
            return vec(v.x / length, v.y / length, v.z / length)
        end,
    },
}
vec3 = function(x, y, z) return setmetatable(vec(x, y, z), vectorMethods) end
MatrixF = function()
    return { setColumn = function(self, i, v) self[i] = vec(v.x, v.y, v.z) end }
end
quatFromDir = function() return { x = 0, y = 0, z = 0, w = 1 } end

local rays, slope, bank, night = 0, 0, 0, false
local edge = { dx = 0, dy = 1, dz = 0, length = 1000 }
package.loaded["ge/extensions/beamjoy/ghostTrafficRoads"] = {
    closest = function() return edge, 100, 1 end,
    point = function() return 0, 0, 2 end,
    profile = function()
        rays = rays + 6
        return 2, bank
    end,
}
local render = require("ge/extensions/beamjoy/ghostTrafficRender")

local function close(actual, expected, label, tolerance)
    assert(math.abs(actual - expected) <= (tolerance or 1e-8),
        label .. ": " .. tostring(actual) .. " ~= " .. tostring(expected))
end

local function trackOf(id)
    for i = 1, debug.getinfo(render.getPose, "u").nups do
        local name, value = debug.getupvalue(render.getPose, i)
        if name == "tracks" then return value[id] end
    end
    error("renderer has no track store")
end

local markerShape = "/art/shapes/beamjoy/ghostTrafficMarker.dae"
local spawned, assetExists, badMarker, badBody = {}, true, false, false
FS = { fileExists = function(_, path) return assetExists and path == markerShape end }
scenetree = { findObject = function() end }
core_environment = { getLightState = function() return { isNight = night } end }

createObject = function(kind)
    assert(kind == "TSStatic" or kind == "SpotLight")
    local object = { kind = kind, fields = {}, hidden = true }
    spawned[#spawned + 1] = object
    function object:setField(name, _, value) self.fields[name] = value end
    function object:registerObject()
        assert(self.canSave == false)
        if self.fields.shapeName == markerShape then
            assert(self.useInstanceRenderData and not self.dynamic)
            assert(self.fields.collisionType == "None" and self.fields.decalType == "None")
            assert(self.fields.castShadows == "false")
        end
        return true
    end
    function object:getWorldBox()
        assert(not self.transform, "mesh bounds sampled at identity")
        if self.fields.shapeName == markerShape and not badMarker then
            return { minExtents = vec(-0.095, -0.0175, -0.035), maxExtents = vec(0.095, 0.0175, 0.035) }
        elseif badBody then
            return {}
        end
        return { minExtents = vec(-1, -2.3, 0), maxExtents = vec(1, 2.1, 1.5) }
    end
    function object:setTransform(matrix)
        self.transform = { [0] = matrix[0], matrix[1], matrix[2], matrix[3] }
        for i = 0, 3 do
            local v = self.transform[i]
            assert(v.x == v.x and v.y == v.y and v.z == v.z, "finite transform")
        end
    end
    function object:setHidden(hidden) self.hidden = hidden end
    function object:setPosRot() end
    function object:delete() self.deleted, self.hidden = true, true end
    return object
end

local function ofKind(kind, visibleOnly)
    local result = {}
    for _, object in ipairs(spawned) do
        local actual = object.fields.shapeName == markerShape and "marker" or object.kind
        if actual == kind and (not visibleOnly or not object.hidden) then
            result[#result + 1] = object
        end
    end
    return result
end

local function reset(settings)
    render.reset()
    spawned, rays, slope, bank, night = {}, 0, 0, 0, false
    edge.dz = slope
    assetExists, badMarker, badBody = true, false, false
    if settings then render.setSettings(settings) end
end

local function frame(dt, distance, shape)
    render.update(dt, vec(0, -(distance or 10), 2), shape or "body.dae")
end

local function row(id, x, y, yaw, speed, flags)
    return { id, x * 10, y * 10, yaw, speed * 10, 1, flags }
end

local function snapshot(yaw, speed, x, flags)
    render.receive({ row(1, x or 0, 0, yaw, speed, flags) })
end

local function angles()
    local body = assert(ofKind("TSStatic", true)[1])
    return math.deg(math.asin(body.transform[1].z)), math.deg(math.asin(body.transform[0].z))
end

local motionOn = { ghostBodyMotion = true }
local markersOn = { ghostEmissiveLights = true }

-- Network flags and driving input are inert with the default settings.
reset()
snapshot(0, 10, 0, 7)
frame(0)
frame(0.2)
snapshot(15, 24, 0, 7)
frame(0.2)
local pitch, roll = angles()
close(pitch, 0, "default pitch")
close(roll, 0, "default roll")
assert(#ofKind("marker") == 0, "markers disabled by default")

-- Yaw wrapping gives the same small right turn as 0 -> 1.
local function turn(start, finish)
    reset(motionOn)
    snapshot(start, 15)
    frame(0)
    frame(0.2)
    snapshot(finish, 15)
    frame(0.2)
    local p, r = angles()
    close(p, 0, "constant-speed pitch")
    return r
end
local wrapped = turn(359, 0)
assert(wrapped > 0 and wrapped < 1, "right turn raises the right side")
close(wrapped, turn(0, 1), "359 -> 0 shortest-angle yaw")
close(-wrapped, turn(0, 359), "left turn lowers the right side")

local function saturatedMotion(direction, distance)
    reset(motionOn)
    snapshot(0, 160)
    frame(0, distance)
    for i = 1, 14 do
        frame(i == 1 and 0.2 or 0, distance)
        snapshot((i * 12 * direction) % 360, 160 + i * 10 * direction)
        frame(0.2, distance)
    end
    return angles()
end
pitch, roll = saturatedMotion(1, 50)
close(pitch, 2, "acceleration pitch limit", 0.001)
close(roll, 3, "right turn roll limit", 0.005)
pitch, roll = saturatedMotion(-1, 50)
close(pitch, -2, "braking pitch limit", 0.001)
close(roll, -3, "left turn roll limit", 0.005)
local midPitch, midRoll = saturatedMotion(1, 65)
close(midPitch, 1, "middle of pitch fade", 0.001)
close(midRoll, 1.5, "middle of roll fade", 0.003)
pitch, roll = saturatedMotion(1, 80)
close(pitch, 0, "pitch at fade limit")
close(roll, 0, "roll at fade limit")

local function roadPose(settings)
    reset(settings)
    slope, bank = 0.12, -0.09
    edge.dz = slope
    snapshot(0, 8)
    frame(0)
    frame(0.2)
    snapshot(30, 20)
    frame(0.2)
    local pose, track = render.getPose(1), trackOf(1)
    return { track.pitch, track.roll, pose.x, pose.y, pose.yaw, pose.speed, pose.cfgIdx, rays,
        render.getHandoffPose(1) }
end
local withoutMotion = roadPose({})
local withMotion = roadPose(motionOn)
assert(#withMotion == 14, "handoff exposes the complete road pose")
for i, value in ipairs(withoutMotion) do close(withMotion[i], value, "unchanged road, network and handoff pose") end
assert(angles() > math.deg(math.atan(slope)), "road pose receives visual tilt at placement")

local function tilted()
    reset(motionOn)
    snapshot(0, 10)
    frame(0)
    frame(0.2)
    snapshot(20, 24)
    frame(0.2)
    assert(angles() > 0)
end
local function flat(label)
    local p, r = angles()
    close(p, 0, label .. " pitch")
    close(r, 0, label .. " roll")
end

tilted()
snapshot(40, 35, 26)
frame(0)
flat("teleport")
tilted()
snapshot(25, 26)
frame(0.005)
snapshot(40, 35)
frame(0 / 0)
flat("invalid snapshot interval and frame delta")
tilted()
frame(0.66)
flat("expired motion sample")
tilted()
frame(5.01)
assert(#ofKind("TSStatic", true) == 0 and trackOf(1).motion == nil, "stale track clears motion")
snapshot(40, 35)
frame(0)
flat("fresh snapshot after stale track")
tilted()
render.setShell(1, 0, 0, 2, 0, 1, 1)
frame(0)
flat("shell")
render.setShell(1)
frame(0)
flat("return from shell")
tilted()
render.hideGhost(1)
assert(#ofKind("TSStatic", true) == 0 and trackOf(1).motion == nil, "hide resets motion")
render.showGhost(1)
frame(0)
flat("show without replacement pose")
tilted()
render.showGhost(1, { x = 0, y = 0, yaw = 40, speed = 35, cfgIdx = 1 }, true)
frame(0)
flat("show with replacement pose")
tilted()
frame(0, 10, "alternate.dae")
flat("shape change")
tilted()
render.setSettings({})
frame(0)
flat("motion disabled")
tilted()
render.reset()
snapshot(40, 35)
frame(0)
flat("reset")

local function markerColors()
    local amber, red, white = 0, 0, 0
    for _, marker in ipairs(ofKind("marker", true)) do
        local r, g = marker.fields.instanceColor:match("^(%S+) (%S+)")
        assert(r and g)
        if tonumber(g) > 0.8 then white = white + 1
        elseif tonumber(g) > 0.1 then amber = amber + 1
        else red = red + 1 end
    end
    return amber, red, white
end

-- The last row field is optional and the blink phase is local.
reset(markersOn)
snapshot(0, 10)
frame(0)
assert(#ofKind("marker") == 0, "legacy row stays dark in daylight")
snapshot(0, 10, 0, 7)
frame(0)
local amber, red = markerColors()
assert(amber == 2 and red == 1, "brake and both turn signals")
frame(0.4)
amber, red = markerColors()
assert(amber == 0 and red == 1, "locally timed off phase")
frame(0.4)
amber, red = markerColors()
assert(amber == 2 and red == 1, "locally timed repeat")
snapshot(0, 10, 0, 2)
frame(0)
local left = assert(ofKind("marker", true)[1])
assert(#ofKind("marker", true) == 1 and left.transform[3].x < 0, "left flag lights the left side")
snapshot(0, 10, 0, 4)
frame(0)
local right = assert(ofKind("marker", true)[1])
assert(#ofKind("marker", true) == 1 and right.transform[3].x > 0, "right flag lights the right side")
snapshot(0, 10, 0, "7")
frame(0)
assert(#ofKind("marker", true) == 0, "invalid optional flags stay dark")

reset(markersOn)
night = true
snapshot(0, 10)
frame(0, 20)
amber, red = markerColors()
assert(amber == 0 and red == 2, "legacy row has night taillights at 20 m")
for _, marker in ipairs(ofKind("marker", true)) do assert(marker.transform[3].y < -2.3) end
frame(0, -20)
local _, _, white = markerColors()
assert(white == 2, "only the camera-facing headlights are drawn")
for _, marker in ipairs(ofKind("marker", true)) do assert(marker.transform[3].y > 2.1) end
frame(0, 19.9)
assert(#ofKind("marker", true) == 0, "night markers suppressed below 20 m")
frame(0, 160)
assert(#ofKind("marker", true) == 2, "night markers visible at 160 m")
frame(0, 160.1)
assert(#ofKind("marker", true) == 0, "night markers released beyond 160 m")
snapshot(0, 10, 0, 7)
frame(0, 100)
amber, red = markerColors()
assert(amber == 0 and red == 2, "only night markers at 100 m")
frame(0, 99.9)
amber, red = markerColors()
assert(amber == 2 and red == 1, "brake and indicators just inside 100 m")

reset(markersOn)
night = true
local rows = {}
for id = 1, 12 do rows[id] = row(id, 0, id * 4, 0, 10, 7) end
render.receive(rows)
frame(0, 20)
local visible = ofKind("marker", true)
assert(#ofKind("marker") == 24 and #visible == 24, "global marker allocation and visibility limits")
local cars = {}
for _, marker in ipairs(visible) do
    local id = math.floor((marker.transform[3].y + 2.32) / 4 + 0.5)
    cars[id] = (cars[id] or 0) + 1
end
for id = 1, 8 do
    assert(cars[id] == 3, "three markers for each of the nearest eight cars")
    cars[id] = nil
end
assert(next(cars) == nil and #ofKind("SpotLight") == 8, "eight existing spotlights remain independent")

render.hideGhost(1)
assert(#ofKind("marker", true) == 21, "REAL hide releases its markers immediately")
frame(0, 20)
assert(#ofKind("marker") == 24 and #ofKind("marker", true) == 24, "next car reuses the marker pool")
render.showGhost(1)
frame(0, 20)
render.setShell(1, 0, 4, 2, 0, 1, 1)
assert(#ofKind("marker", true) == 21, "shell releases its markers immediately")
render.receive({})
assert(#ofKind("marker", true) == 0, "AOI removal releases all markers")
render.setShell(1)
render.receive(rows)
frame(0, 20)
frame(5.01, 20)
assert(#ofKind("marker", true) == 0, "stale snapshot hides all markers")
render.receive(rows)
frame(0, 20)
assert(#ofKind("marker", true) > 0, "new snapshot reuses markers after expiry")
render.setSettings({})
assert(#ofKind("marker", true) == 0, "toggle releases markers")
render.reset()
for _, object in ipairs(spawned) do assert(object.deleted, "reset deletes all active and pooled objects") end

for _, failure in ipairs({ "missing asset", "failed import", "unknown dimensions" }) do
    reset(markersOn)
    assetExists, badMarker, badBody = failure ~= "missing asset", failure == "failed import", failure == "unknown dimensions"
    snapshot(0, 10, 0, 7)
    frame(0)
    assert(#ofKind("TSStatic", true) == 1 and #ofKind("marker", true) == 0, failure .. " skips markers")
    local count = #ofKind("marker")
    frame(0)
    assert(#ofKind("marker") == count, failure .. " does not retry every frame")
end

print("Ghost Traffic render regression passed")
