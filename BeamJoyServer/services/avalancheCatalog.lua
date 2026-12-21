-- Server allowlist and measured starting profiles for the Avalanche pool.
-- Measured bounds come from live BeamNG 0.40 OOBB; track checks used the release profiles below.
local M = {}

M.entries = {
    { model = "rocks", config = "rock2", category = "rocks", massKg = 1440,
        partSlot = "rocks", partName = "rocks_2",
        estimatedBounds = { x = 1.01, y = 0.97, z = 0.91 },
        measuredBounds = { x = 1.04, y = 0.97, z = 0.91 }, centerToRef = { x = -0.23, y = -0.35, z = 0.45 },
        nodeCount = 16, clusterCount = 1, verifiedTracks = { Bumps = false, ["Straight Up"] = true },
        releaseSpeedByTrack = { Bumps = 26, ["Straight Up"] = 28 },
        -- Bumps: stuck after 37.625 m (t_stuck = 8.334 s); retained for existing pool compatibility.
        status = "limited", enabled = true },
    { model = "rocks", config = "rock7", category = "rocks", massKg = 230,
        partSlot = "rocks", partName = "rocks_7",
        estimatedBounds = { x = 0.38, y = 0.48, z = 0.33 },
        measuredBounds = { x = 0.38, y = 0.48, z = 0.33 }, centerToRef = { x = -0.11, y = -0.13, z = 0.16 },
        nodeCount = 14, clusterCount = 1, verifiedTracks = { Bumps = true, ["Straight Up"] = true },
        releaseSpeedByTrack = { Bumps = 22, ["Straight Up"] = 26 },
        status = "verified", enabled = true },
    { model = "rocks", config = "rock5", category = "rocks", massKg = 400,
        partSlot = "rocks", partName = "rocks_5",
        estimatedBounds = { x = 0.78, y = 0.62, z = 0.57 },
        measuredBounds = { x = 0.85, y = 0.61, z = 0.60 }, centerToRef = { x = -0.27, y = -0.06, z = 0.29 },
        nodeCount = 16, clusterCount = 1, verifiedTracks = { Bumps = false, ["Straight Up"] = false },
        status = "rejected", rejectionReason = "stuck_early_on_both_tracks", enabled = false },
    { model = "tirestacks", config = "4tires", category = "tirestacks", massKg = 125,
        mainPartName = "tirestack", partSlot = "tirestack_type", partName = "tirestack_02a",
        estimatedBounds = { x = 0.65, y = 0.54, z = nil },
        measuredBounds = { x = 0.65, y = 0.54, z = 2.50 }, centerToRef = { x = -0.19, y = -0.27, z = 1.25 },
        nodeCount = 22, clusterCount = 1, verifiedTracks = { Bumps = false, ["Straight Up"] = false },
        status = "rejected", rejectionReason = "stuck_early_on_both_tracks", enabled = false },
    { model = "tirestacks", config = "6tires", category = "tirestacks", massKg = 65,
        mainPartName = "tirestack", partSlot = "tirestack_type", partName = "tirestack_01a",
        measuredBounds = { x = 0.65, y = 0.54, z = 1.23 }, centerToRef = { x = -0.18, y = -0.27, z = 0.61 },
        nodeCount = 18, clusterCount = 1, verifiedTracks = { Bumps = false, ["Straight Up"] = false },
        status = "rejected", rejectionReason = "stuck_early_on_both_tracks", enabled = false },
    -- The 75-node coils jitter at rest at 0.027-0.071 m/s in live measurements.
    { model = "steel_coil", config = "2ton_brass", category = "steel_coil", massKg = 2000,
        mainPartName = "steel_coil", partSlot = "steel_coil_type", partName = "steel_coil_brass",
        estimatedBounds = { x = 0.96, y = 0.762, z = nil },
        measuredBounds = { x = 0.38, y = 0.96, z = 0.96 }, centerToRef = { x = 0, y = 0, z = 0 },
        nodeCount = 75, clusterCount = 1, verifiedTracks = { Bumps = true, ["Straight Up"] = true },
        padLandingOffset = 0.02, padSpeedTolerance = 0.15,
        status = "verified", enabled = true },
    { model = "steel_coil", config = "2ton_alu", category = "steel_coil", massKg = 2000,
        mainPartName = "steel_coil", partSlot = "steel_coil_type", partName = "steel_coil_aluminium",
        estimatedBounds = { x = 1.12, y = 0.889, z = nil },
        measuredBounds = { x = 0.88, y = 1.12, z = 1.12 }, centerToRef = { x = 0, y = 0, z = 0 },
        nodeCount = 75, clusterCount = 1, verifiedTracks = { Bumps = true, ["Straight Up"] = true },
        padLandingOffset = 0.02, padSpeedTolerance = 0.15,
        -- Narrow live margins: Bumps ceiling 0.540 m; Straight Up lateral about 0.035 m.
        status = "verified", enabled = true },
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

-- Presets select catalog entries in order; track verification is checked below.
M.difficulties = {
    easy = { poolSize = 4, intervalMin = 4, intervalMax = 6, intervalSeconds = 5,
        props = { { model = "rocks", config = "rock7" }, { model = "steel_coil", config = "2ton_brass" } } },
    medium = { poolSize = 8, intervalMin = 2, intervalMax = 4, intervalSeconds = 3,
        props = { { model = "rocks", config = "rock7" }, { model = "steel_coil", config = "2ton_brass" },
            { model = "steel_coil", config = "2ton_alu" } } },
    hard = { poolSize = 12, intervalMin = 1, intervalMax = 2, intervalSeconds = 1.5,
        props = { { model = "rocks", config = "rock7" }, { model = "steel_coil", config = "2ton_brass" },
            { model = "steel_coil", config = "2ton_alu" }, { model = "rocks", config = "rock2" } } },
}
M.poolSizeMin, M.poolSizeMax = 1, 12
M.intervalMin, M.intervalMax = 1, 30
M.roundDurationMin, M.roundDurationMax, M.roundDurationDefault = 30, 900, 180
M.propGhostMin, M.propGhostMax, M.propGhostDefault = 0, 10, 3

function M.find(model, config)
    for _, entry in ipairs(M.entries) do
        if entry.model == model and entry.config == config then return entry end
    end
end

function M.isAllowed(model, config)
    local entry = M.find(model, config)
    return entry ~= nil and entry.enabled == true
end

function M.getAllowedPropsForDifficulty(difficulty, trackId)
    if type(trackId) ~= "string" or trackId == "" then return nil, "prop_catalog_unavailable" end
    local preset = M.difficulties[difficulty]
    local allowed = {}
    for _, prop in ipairs(preset and preset.props or {}) do
        local entry = M.find(prop.model, prop.config)
        if entry and entry.enabled == true
            and entry.verifiedTracks and entry.verifiedTracks[trackId] == true then
            allowed[#allowed + 1] = entry
        end
    end
    if #allowed == 0 then return nil, "prop_catalog_unavailable" end
    return allowed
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

function M.clampRoundDuration(value)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge
        or value < M.roundDurationMin or value > M.roundDurationMax or value % 1 ~= 0 then return nil end
    return value
end

function M.clampPropGhost(value)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge
        or value < M.propGhostMin or value > M.propGhostMax or value * 2 % 1 ~= 0 then return nil end
    return value
end

return M
