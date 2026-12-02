--- Avalanche's in-world finish gate, rendered from the runner's applied runtime route snapshot.
--- Uses an owned shape layer so marker cleanup never clears another activity's visuals.
local M = { dependencies = { "shape" }, visible = false }
local layer

local function onInit()
    layer = shape.layer("beamjoy-avalanche-finish")
end

local function hide()
    if layer then layer.reset() end
    M.visible = false
end

local function onBJAvalancheState(state)
    hide()
    local route = type(state) == "table" and state.runtimeRoute or nil
    if not route or type(route.finish) ~= "table" or type(route.forward) ~= "table" then return end
    local p, f = route.finish, route.forward
    local width = tonumber(route.finishWidth)
    if not width or width <= 0 then return end
    local fx, fy = tonumber(f.x), tonumber(f.y)
    local x, y, z = tonumber(p.x), tonumber(p.y), tonumber(p.z)
    if not fx or not fy or not x or not y or not z then return end
    local half = width / 2
    local sideX, sideY = -fy * half, fx * half
    local left = vec3(x + sideX, y + sideY, z)
    local right = vec3(x - sideX, y - sideY, z)
    local lift = vec3(0, 0, 0.15)
    local green = BJColor(0.15, 1, 0.3, 0.95)
    local glow = BJColor(0.15, 1, 0.3, 0.28)
    -- Race-style gate: a broad, visible ground stripe plus upright edge markers and a label.
    layer.addLine(left + lift, 0.65, right + lift, 0.65, glow)
    layer.addCylinder(left, left + vec3(0, 0, 7), 0.35, green)
    layer.addCylinder(right, right + vec3(0, 0, 7), 0.35, green)
    layer.addLine(left + vec3(0, 0, 7), 0.25, right + vec3(0, 0, 7), 0.25, green)
    layer.addText("FINISH", vec3(x, y, z + 8), green)
    M.visible = true
end

M.onInit = onInit
M.onBJAvalancheState = onBJAvalancheState
M.onServerLeave = hide
return M
