-- SPDX-License-Identifier: GPL-3.0-only
local function noop() end

function table.assign(target, source)
    for key, value in pairs(source) do target[key] = value end
    return target
end

function table.clone(source)
    return table.assign({}, source)
end

function table.compare(a, b)
    for key, value in pairs(a) do
        if value ~= b[key] then return false end
    end
    for key in pairs(b) do
        if a[key] == nil then return false end
    end
    return true
end

function table.filter(source, predicate)
    local result = {}
    for _, value in ipairs(source) do
        if predicate(value) then result[#result + 1] = value end
    end
    return result
end

local tableMethods = { sort = table.sort }
function tableMethods:map(transform)
    local result = {}
    for key, value in pairs(self) do result[key] = transform(value) end
    return result
end
function tableMethods:forEach(callback)
    for key, value in pairs(self) do callback(value, key) end
end
function Table(entries) return setmetatable(entries or {}, { __index = tableMethods }) end

AddPreloadedDependencies = noop
InitPreloadedDependencies = noop
GetCurrentTimeMillis = function() return 0 end
FS = { findFiles = function() return {} end }
core_jobsystem = { create = function(run) run({}) end }
extensions = { core_jobsystem = core_jobsystem, gameplay_traffic = {} }
beamjoy_vehicles = { getAllVehicleConfigs = function() return Table({ simple_traffic = { label = "Stock" } }) end }

local handlers, writes, uiSettings = {}, {}, nil
beamjoy_communications = {
    addHandler = noop,
    send = function(event, payload)
        assert(event == "trafficSettings")
        writes[#writes + 1] = payload
    end,
}
beamjoy_communications_ui = {
    addHandler = function(event, handler) handlers[event] = handler end,
    send = function(event, payload)
        assert(event == "BJTrafficSettings")
        uiSettings = payload
    end,
}

local traffic = dofile("BeamJoyClient/lua/ge/extensions/beamjoy/traffic.lua")
traffic.onInit()
traffic.data.models = { "simple_traffic", "missing_model", "vehGroup:missing" }
traffic.data.ghostRealPoolSize = 42

handlers.BJRequestTrafficSettings()
assert(#writes == 0, "requesting traffic settings must not send a server update")
assert(uiSettings.models.missing_model == nil)
assert(table.compare(uiSettings.data.models, { "simple_traffic", "missing_model", "vehGroup:missing" }))
assert(uiSettings.data.ghostRealPoolSize == 42)
assert(uiSettings.data.ghostGreenWave == true)
assert(uiSettings.data.ghostLaneOffset == true)
assert(uiSettings.data.ghostMainRoadPriority == true)
assert(uiSettings.data.ghostOvertake == 0.30)
assert(uiSettings.data.ghostPlayerReaction == false)
assert(uiSettings.data.ghostNightDensityPct == 100)
assert(uiSettings.data.ghostEmissiveLights == false)
assert(uiSettings.data.ghostBodyMotion == false)
assert(uiSettings.data.ghostCatalogCap == 8)
assert(uiSettings.data.ghostUseCustomPlates == nil)
assert(uiSettings.data.ghostUseExtendedPalette == nil)

handlers.BJTrafficSettings({
    models = { "simple_traffic", "vehGroup:missing" },
    ghostRealPoolSize = 40,
    ghostGreenWave = false,
    ghostLaneOffset = false,
    ghostMainRoadPriority = false,
    ghostOvertake = 0.55,
    ghostPlayerReaction = true,
    ghostNightDensityPct = 75,
    ghostEmissiveLights = true,
    ghostBodyMotion = true,
    ghostCatalogCap = 10,
})
assert(#writes == 1)
assert(table.compare(writes[1].models, { "simple_traffic", "vehGroup:missing" }))
assert(writes[1].ghostRealPoolSize == 40)
assert(writes[1].ghostGreenWave == false)
assert(writes[1].ghostLaneOffset == false)
assert(writes[1].ghostMainRoadPriority == false)
assert(writes[1].ghostOvertake == 0.55)
assert(writes[1].ghostPlayerReaction == true)
assert(writes[1].ghostNightDensityPct == 75)
assert(writes[1].ghostEmissiveLights == true)
assert(writes[1].ghostBodyMotion == true)
assert(writes[1].ghostCatalogCap == 10)
assert(writes[1].ghostUseCustomPlates == nil)
assert(writes[1].ghostUseExtendedPalette == nil)

print("traffic settings regression PASS")
