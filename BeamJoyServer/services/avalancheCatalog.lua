-- Server allowlist and measured starting profiles for the Avalanche pool.
-- JBeam dimensions are estimates, not collision bounds or a gameplay-safety guarantee.
local M = {}

M.entries = {
    { model = "rocks", config = "rock2", category = "rocks", massKg = 1440,
        partSlot = "rocks", partName = "rocks_2",
        estimatedBounds = { x = 1.01, y = 0.97, z = 0.91 }, status = "current", enabled = true },
    { model = "rocks", config = "rock7", category = "rocks", massKg = 230,
        partSlot = "rocks", partName = "rocks_7",
        estimatedBounds = { x = 0.38, y = 0.48, z = 0.33 }, status = "experimental", enabled = false },
    { model = "rocks", config = "rock5", category = "rocks", massKg = 400,
        partSlot = "rocks", partName = "rocks_5",
        estimatedBounds = { x = 0.78, y = 0.62, z = 0.57 }, status = "experimental", enabled = false },
    { model = "tirestacks", config = "4tires", category = "tirestacks", massKg = 125,
        estimatedBounds = { x = 0.65, y = 0.54, z = nil }, status = "experimental", enabled = false },
    { model = "tirestacks", config = "6tires", category = "tirestacks", massKg = 65,
        estimatedBounds = nil, status = "experimental", enabled = false },
    { model = "steel_coil", config = "2ton_brass", category = "steel_coil", massKg = 2000,
        estimatedBounds = { x = 0.96, y = 0.762, z = nil }, status = "experimental", enabled = false },
}

-- The measured locations are references for route validation. Runtime placements still use the
-- loaded route spline and arena offset so a profile cannot put a prop outside its reserved arena.
M.profiles = {
    Bumps = {
        reference = { x = 200, y = 500, z = 445.77 }, height = 1,
        heading = "route_downhill", releaseSpeed = 12,
        spawnProgress = { 0.78, 0.66, 0.54, 0.42 }, offsetAware = true,
    },
    ["Straight Up"] = {
        reference = { x = 86.70, y = -18.67, z = 818.23 }, height = 1,
        heading = { x = 0.229, y = 0.973 }, releaseSpeed = 18,
        releaseVelocity = { x = 4.096, y = 17.528, z = 0 },
        spawnProgress = { 0.78, 0.66, 0.54, 0.42 }, offsetAware = true,
    },
}

-- All presets use the single enabled model/config. Larger pools are code-ready but not
-- evidence that the current BeamMP MaxCars budget will accept every size on a live server.
M.difficulties = {
    easy = { poolSize = 4, intervalMin = 4, intervalMax = 6, intervalSeconds = 5 },
    medium = { poolSize = 8, intervalMin = 2, intervalMax = 4, intervalSeconds = 3 },
    hard = { poolSize = 12, intervalMin = 1, intervalMax = 2, intervalSeconds = 1.5 },
}
M.poolSizeMin, M.poolSizeMax = 1, 12
M.intervalMin, M.intervalMax = 1, 30

function M.find(model, config)
    for _, entry in ipairs(M.entries) do
        if entry.model == model and entry.config == config then return entry end
    end
end

function M.isAllowed(model, config)
    local entry = M.find(model, config)
    return entry ~= nil and entry.enabled == true
end

function M.clampPoolSize(value)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then return nil end
    if value < M.poolSizeMin or value > M.poolSizeMax or value % 1 ~= 0 then return nil end
    return value
end

function M.clampInterval(value)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then return nil end
    if value < M.intervalMin or value > M.intervalMax then return nil end
    return value
end

return M
