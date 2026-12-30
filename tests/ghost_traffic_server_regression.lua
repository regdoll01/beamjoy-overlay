-- SPDX-License-Identifier: GPL-3.0-only
local clock, messages, packets, callbacks, registered = 10, {}, {}, {}, {}
local function encode(value)
    if type(value) == "number" then return tostring(value) end
    if type(value) == "string" then return '"' .. value .. '"' end
    local children = {}
    for i, child in ipairs(value) do children[i] = encode(child) end
    return "[" .. table.concat(children, ",") .. "]"
end
local inputs = {}
utils_json = { stringifyRaw = encode, parse = function(input) return inputs[input] end }
MP = {
    RegisterEvent = function(event, callback) registered[event] = callback end,
    CreateTimer = function() return { GetCurrent = function() return clock end } end,
    GetPositionRaw = function(pid)
        return { pos = { pid == 2 and 900000 or -900000, -900000, 0 } }, ""
    end,
    TriggerClientEvent = function(pid, event, data)
        assert(event == "BJGhostTrafficSnap" and #data < 3800)
        packets[#packets + 1] = { pid, data }
    end,
}
communications_tx = {
    ALL_PLAYERS = -1,
    sendToPlayer = function(pid, event, ...) messages[#messages + 1] = { pid, event, ... } end,
}
communications_rx = { addHandler = function(name, callback) callbacks[name] = callback end }
GetCurrentTime = function() return clock end
services_config = { data = { Traffic = { enabled = true } } }
local players = {
    [1] = { playerID = 1, vehicles = { [0] = {} } },
    [2] = { playerID = 2, vehicles = { [0] = {} } },
    [3] = { playerID = 3, vehicles = { [0] = {} } },
}
services_players = { players = players }
services_ghostTrafficPool = dofile("BeamJoyServer/services/ghostTrafficPool.lua")
local svc = dofile("BeamJoyServer/services/ghostTraffic.lua")
services_ghostTraffic = svc
services_ghostTrafficPool.onInit()
svc.onInit()
local rx = _G[registered.BJGhostTrafficSnap]
local function connect(pid)
    callbacks.clientConnection({ senderID = pid, sender = players[pid] })
end
local function lastAssignment()
    for i = #messages, 1, -1 do
        if messages[i][2] == "ghostTrafficHostAssign" then return messages[i][1], messages[i][3] end
    end
end
local function send(pid, gen, seq, part, count, rows)
    local payload = { gen, seq, part, count, rows }
    local data = encode(payload)
    inputs[data] = payload
    rx(pid, data)
end

assert(svc.getConfig().backend == "native" and not svc.isActive())
assert(svc.getConfig().ghostMaxGhosts == 120 and svc.getConfig().ghostMaxRealVehicles == 10)
assert(svc.getConfig().ghostRealPoolSize == 16)
do
    local config = assert(loadfile("BeamJoyServer/services/config.lua"))
    local stored = { Traffic = { ghostMaxRealVehicles = 25 } }
    local function assign(target, source)
        for key, value in pairs(source) do
            target[key] = type(value) == "table" and assign(target[key] or {}, value) or value
        end
        return target
    end
    setfenv(config, setmetatable({
        Table = function(t) return setmetatable(t or {}, { __index = { insert = table.insert } }) end,
        dao_config = { get = function() return stored end, save = function() end },
        dao_whitelist = { read = function() return '{"Enabled":false,"PlayerNames":[]}' end, save = function() end },
        utils_json = { parse = function() return { Enabled = false, PlayerNames = {} } end },
        services_lang = { langs = { ["en-US"] = true } },
        services_consoleCommands = { register = function() end },
        table = setmetatable({
            assign = assign,
            clone = function(value) return assign({}, value) end,
            forEach = function(values, fn) for key, value in pairs(values) do fn(value, key) end end,
            length = function(values) return #values end,
            filter = function(values) return values end,
            compare = function(a, b) return #a == #b end,
        }, { __index = table }),
    }, { __index = _G }))
    local original = services_config
    services_config = config()
    assert(services_config.data.Traffic.ghostRealPoolSize == 16)
    services_config.onInit()
    assert(svc.getConfig().ghostRealPoolSize == 25, "old saved config keeps a pool large enough for 25 active cars")
    assert(svc.validateSettings({}).ghostRealPoolSize == 25)
    services_config = original
end
assert(svc.validateSettings({ backend = "ghost", ghostMaxGhosts = 0, ghostMaxRealVehicles = 1 }))
assert(svc.validateSettings({ ghostMaxRealVehicles = 1, ghostRealPoolSize = 1 }).ghostRealPoolSize == 1)
local maxSettings = { ghostMaxGhosts = 1000, ghostGhostsPerPlayer = 1000, ghostMaxRealVehicles = 50,
    ghostRealPoolSize = 100, ghostRealPerPlayer = 50, ghostAutoDistribute = true }
local validatedMax = svc.validateSettings(maxSettings)
for key, value in pairs(maxSettings) do assert(validatedMax[key] == value, key) end
local ranges = {
    ghostGhostsPerPlayer = { 0, 1000, 120 },
    ghostRealPerPlayer = { 1, 50, 10 },
    ghostSpawnRadius = { 200, 600, 340 },
    ghostPromoteDist = { 45, 180, 95 },
    ghostMinDist = { 0, 500, 0 },
    ghostAggression = { 0.10, 1.00, 0.30, 0.42 },
    ghostOvertake = { 0.00, 1.00, 0.30, 0.42 },
    ghostLampScale = { 10, 300, 25 },
    ghostLampDist = { 50, 500, 100 },
    ghostNightDensityPct = { 50, 100, 100 },
    ghostCatalogCap = { 8, 12, 8 },
}
for key, range in pairs(ranges) do
    local min, max, default, fraction = unpack(range)
    local values = key == "ghostMinDist" and { ghostSpawnRadius = 600 } or {}
    assert(svc.getConfig()[key] == default, key)
    for _, value in ipairs({ min, max, fraction }) do
        values[key] = value
        assert(svc.validateSettings(values)[key] == value, key)
    end
    for _, value in ipairs({ min - 0.01, max + 0.01, tostring(min), 0 / 0, math.huge, false }) do
        assert(not svc.validateSettings({ [key] = value }), key)
    end
    if not fraction then assert(not svc.validateSettings({ [key] = min + 0.5 }), key) end
    services_config.data.Traffic[key] = "invalid"
    assert(svc.getConfig()[key] == default, key)
    services_config.data.Traffic[key] = nil
end
for _, minDist in ipairs({ 200, 300 }) do
    local config, reason = svc.validateSettings({ ghostMinDist = minDist, ghostSpawnRadius = 200 })
    assert(config == nil and reason == "beamjoy.ghostTraffic.invalidSettings")
end
do
    local config, reason = svc.validateSettings({ ghostMinDist = 330, ghostSpawnRadius = 340 })
    assert(config == nil and reason == "beamjoy.ghostTraffic.invalidSettings")
    assert(svc.validateSettings({ ghostMinDist = 320, ghostSpawnRadius = 340 }).ghostMinDist == 320)

    local stored = services_config.data.Traffic
    stored.ghostMinDist = 330
    assert(svc.getConfig().ghostMinDist == 320 and stored.ghostMinDist == 330,
        "old saved settings use the same buffer without changing the stored value")
    assert(svc.validateSettings({ ghostMaxGhosts = 10 }).ghostMinDist == 320,
        "old minDist does not block an unrelated settings change")
    stored.ghostMinDist = nil
end
for _, poolSize in ipairs({ 0, 1, 9, 10.5, 101, "16" }) do
    local config, reason = svc.validateSettings({ ghostRealPoolSize = poolSize })
    assert(config == nil and reason == "beamjoy.ghostTraffic.invalidSettings")
end
local tooManyActive, invalidLimit = svc.validateSettings({ ghostMaxRealVehicles = 17 })
assert(tooManyActive == nil and invalidLimit == "beamjoy.ghostTraffic.invalidSettings")
assert(svc.getConfig().ghostAllowServices and svc.validateSettings({ ghostAllowServices = true }).ghostAllowServices)
assert(svc.validateSettings({ ghostAllowServices = false }).ghostAllowServices == false)
assert(not svc.validateSettings({ ghostAllowServices = "false" }))
assert(svc.getConfig().ghostAutoDistribute == false)
assert(svc.validateSettings({ ghostAutoDistribute = false }).ghostAutoDistribute == false)
assert(not svc.validateSettings({ ghostAutoDistribute = "true" }))
for key, default in pairs({
    ghostGreenWave = true,
    ghostLaneOffset = true,
    ghostMainRoadPriority = true,
    ghostEmissiveLights = false,
    ghostBodyMotion = false,
    ghostPlayerReaction = false,
}) do
    assert(svc.getConfig()[key] == default, key)
    assert(svc.validateSettings({ [key] = not default })[key] == not default, key)
    assert(not svc.validateSettings({ [key] = "invalid" }), key)
end
assert(svc.getConfig().ghostUseCustomPlates == nil)
assert(svc.getConfig().ghostUseExtendedPalette == nil)
for _, invalid in ipairs({ { backend = "other" }, { ghostMaxGhosts = 1001 }, { ghostMaxGhosts = -1 },
    { ghostGhostsPerPlayer = 1001 }, { ghostRealPerPlayer = 51 },
    { ghostMaxGhosts = 5.5 }, { ghostMaxRealVehicles = 0 }, { ghostMaxRealVehicles = 51 },
    { ghostMaxRealVehicles = "25" } }) do
    assert(svc.validateSettings(invalid) == nil)
end

local grids = { "football", "escort", "avalanche", "race", "hunter", "infected", "derby" }
for _, name in ipairs(grids) do
    local key = "services_" .. name .. "Grid"
    _G[key] = { sessions = { { state = "LOBBY" } } }
    local config, errorKey = svc.validateSettings({ backend = "ghost" })
    assert(not config and errorKey == "beamjoy.ghostTraffic.modeActive", name)
    _G[key] = nil
end
services_avalancheGrid = { hasSessions = function() return true end }
assert(not svc.validateSettings({ backend = "ghost" }))
local disabledGhost = svc.validateSettings({ backend = "ghost", enabled = false })
assert(disabledGhost.backend == "ghost" and disabledGhost.enabled == false)
services_config.data.Traffic.backend, services_config.data.Traffic.enabled = "ghost", false
local enabledGhost, reason = svc.validateSettings({ enabled = true })
assert(enabledGhost == nil and reason == "beamjoy.ghostTraffic.modeActive")
services_config.data.Traffic.backend, services_config.data.Traffic.enabled = nil, true
services_avalancheGrid = nil

svc.onSlowUpdate()
connect(2)
connect(1)
connect(3)
local conf = services_config.data.Traffic
conf.backend, conf.ghostMaxGhosts = "ghost", 150
svc.settingsChanged()
local pid, assignment = lastAssignment()
assert(pid == 2 and #assignment.foci == 3)
local gen = assignment.generation
local ctx = { senderID = pid, sender = players[pid] }
local entries = {
    { model = "simple_traffic", config = "vivace_base" },
    { model = "agenty_traffic_fixture", config = "family/van", weight = 25.5 },
}
assert(assignment.catalogConfirmed == false and assignment.catalog[1].config == "vivace_base")
local before = #messages
callbacks.ghostTrafficCatalog({ senderID = 1, sender = players[1] }, gen, entries)
callbacks.ghostTrafficCatalog(ctx, gen - 1, entries)
for _, invalid in ipairs({
    { "../evil", "base", 1 }, { "car", "../base", 1 }, { "car", "/vehicles/car/base.pc", 1 },
    { "car", "a\\base", 1 }, { "car", "a//base", 1 }, { "car", "base.pc", 1 },
    { "car", "base", math.huge }, { "car", "base", 0 / 0 }, { "car", "base", 0 },
    { ("a"):rep(65), "base", 1 }, { "car", ("a"):rep(129), 1 }, { "car", "base", 10001 },
}) do
    callbacks.ghostTrafficCatalog(ctx, gen, { { model = invalid[1], config = invalid[2], weight = invalid[3] } })
end
callbacks.ghostTrafficCatalog(ctx, gen, {})
callbacks.ghostTrafficCatalog(ctx, gen, { entries[1], entries[1] })
callbacks.ghostTrafficCatalog(ctx, gen, { [1] = entries[1], [3] = entries[2] })
local oversized = {}
for i = 1, 13 do oversized[i] = { model = "car", config = "config" .. i } end
callbacks.ghostTrafficCatalog(ctx, gen, oversized)
assert(#messages == before, "invalid catalogs leave the current generation pending")
callbacks.ghostTrafficCatalog(ctx, gen, entries)
local broadcast = messages[#messages]
assert(broadcast[1] == -1 and broadcast[2] == "ghostTrafficCatalog" and broadcast[3] == gen
    and broadcast[4][1].weight == 100 and broadcast[4][2].config == "family/van" and broadcast[4][2].weight == 25.5)
callbacks.ghostTrafficCatalog(ctx, gen, { { model = "other", config = "example" } })
assert(#messages == before + 1, "a confirmed catalog is immutable")
before = #messages
connect(3)
assert(messages[before + 1][2] == "ghostTrafficState" and messages[before + 1][3].catalogConfirmed
    and messages[before + 1][3].catalog[2].model == "agenty_traffic_fixture")
for _, name in ipairs(grids) do
    for _, action in ipairs({ "Start", "StartNow", "Join" }) do
        assert(svc.rejectModeEvent(name .. action, ctx), name .. action)
    end
    assert(svc.rejectModeCommand(name, ctx), name)
end
assert(svc.rejectModeEvent("raceFreeroamStart", ctx))
assert(svc.rejectModeEvent("busRunStarted", ctx))
assert(svc.rejectModeEvent("deliveryStart", ctx))
assert(not svc.rejectModeEvent("raceLeave", ctx))

packets = {}
for part = 3, 1, -1 do
    local chunk = {}
    for i = 1, 50 do
        local id = (part - 1) * 50 + i
        chunk[i] = { id, 9000000 + i, -9000000, 359, 160, 0 }
    end
    send(2, gen, 1, part, 3, chunk)
    if part > 1 then assert(not next(svc.getSnapshot())) end
end
assert(svc.getSnapshot()[150].mode == "GHOST")
assert(svc.setGhostMode(150, "PROMOTING") and svc.getSnapshot()[150].mode == "PROMOTING")
assert(not svc.setGhostMode(150, "invalid"))
local localParts, distantParts = 0, 0
for _, packet in ipairs(packets) do
    if packet[1] == 2 then
        assert(#packet[2] > 1000)
        localParts = localParts + 1
    else
        assert(packet[2]:match("%[%]%]$"))
        distantParts = distantParts + 1
    end
end
assert(localParts == 3 and distantParts == 2)

svc.onPlayerDisconnect(2)
pid, assignment = lastAssignment()
assert(pid == 1 and #assignment.lastSnapshot == 150 and #assignment.foci == 2)
assert(assignment.generation > gen)
assert(assignment.catalogConfirmed and assignment.catalog[2].model == "agenty_traffic_fixture")
send(2, gen, 2, 1, 1, {})
send(1, gen, 2, 1, 1, {})
assert(svc.getSnapshot()[150])

clock = clock + 5
svc.onSlowUpdate()
local currentHost, currentAssignment = lastAssignment()
assert(currentHost == 1 and currentAssignment.generation == assignment.generation,
    "five seconds of host silence do not reset the generation")
clock = clock + 5
svc.onSlowUpdate()
local nextPID, nextAssignment = lastAssignment()
assert(nextPID == 3 and nextAssignment.generation > assignment.generation)
send(3, nextAssignment.generation, 1, 1, 1, {})
assert(not next(svc.getSnapshot()))

svc.onMapChanged()
assert(not next(svc.getSnapshot()) and svc.isActive())
connect(1)
pid, assignment = lastAssignment()
assert(pid == 1 and #assignment.lastSnapshot == 0)
send(1, assignment.generation, 1, 1, 1, { { 1, -9000000, -9000000, 0, 0, 0 } })
assert(svc.getSnapshot()[1])
-- Rows are copied to a dense numeric array before relay, dropping hostile object keys.
send(1, assignment.generation, 2, 1, 1, { { 2, 10, 20, 90, 50, 0, extra = "bad" } })
assert(svc.getSnapshot()[2] and svc.getSnapshot()[2].pose.extra == nil)
assert(#svc.getSnapshot()[2].pose == 6 and svc.getSnapshot()[2].pose[6] == 0)
-- A malformed newer frame must not discard the partially received valid frame.
send(1, assignment.generation, 3, 1, 2, { { 3, 10, 20, 90, 50, 0 } })
send(1, assignment.generation, 4, 1, 1, { { 4, "bad", 20, 90, 50, 0 } })
send(1, assignment.generation, 3, 2, 2, { { 4, 30, 40, 90, 50, 0 } })
assert(svc.getSnapshot()[3] and svc.getSnapshot()[4], "valid incoming frame survives malformed newer seq")
-- Transient GetPositionRaw failure preserves last known focus instead of cutting player stream to zero.
local originalGetPos = MP.GetPositionRaw
players[1].vehicles = { ["0"] = {} }
MP.GetPositionRaw = function(pid)
    if pid == 1 then return nil, "unavailable" end
    return originalGetPos(pid)
end
svc.onSlowUpdate()
packets = {}
send(1, assignment.generation, 5, 1, 1, { { 5, -9000000, -9000000, 0, 0, 0 } })
local preserved = false
for _, packet in ipairs(packets) do
    if packet[1] == 1 and not packet[2]:match("%[%]%]$") then preserved = true end
end
assert(preserved, "transient GetPositionRaw failure keeps last known focus and AOI stream")
-- Keep the last focus while a vehicle is being replaced, then expire both focus and AOI cache.
MP.GetPositionRaw = originalGetPos
players[1].vehicles = {}
clock = clock + 3
packets = {}
svc.onSlowUpdate()
local function assertFocus(suffix)
    for _, packet in ipairs(packets) do
        if packet[1] == 1 and packet[2]:match('^%["foci"') then
            assert(packet[2]:sub(-#suffix) == suffix, "unexpected host foci: " .. packet[2])
            return
        end
    end
    error("host did not receive a focus update")
end
assertFocus("[[1,-900000,-900000]]]")
assert(svc.getSnapshot()[5], "the ghost snapshot survives a short vehicle replacement")
send(1, assignment.generation, 6, 1, 1, { { 5, -9000000, -9000000, 0, 0, 0 } })
players[1].vehicles = { [1] = { isAi = true } }
clock = clock + 8
packets = {}
svc.onSlowUpdate()
assertFocus("[]]")
local distant = { 6, 9000000, -9000000, 0, 0, 0 }
send(1, assignment.generation, 7, 1, 1, { distant })
assert(packets[#packets][2]:find(encode(distant), 1, true), "expired lastFoci no longer filters the AOI stream")

-- A disconnect clears grace immediately, including if the player reconnects without a vehicle.
players[1].vehicles = { [0] = {} }
connect(3)
svc.refreshFoci()
players[1].vehicles = {}
svc.onPlayerDisconnect(1)
local reconnectHost, reconnectAssignment = lastAssignment()
assert(reconnectHost == 3 and #reconnectAssignment.foci == 1 and reconnectAssignment.foci[1][1] == 3,
    "a disconnected player is removed from the focus list immediately")
connect(1)
packets = {}
send(3, reconnectAssignment.generation, 1, 1, 1, { distant })
local reconnected = false
for _, packet in ipairs(packets) do
    if packet[1] == 1 and packet[2]:find(encode(distant), 1, true) then reconnected = true end
end
assert(reconnected, "reconnecting without a vehicle does not restore stale lastFoci")
svc.onPlayerDisconnect(3)
players[1].vehicles = { [0] = {} }
pid, assignment = lastAssignment()
assert(pid == 1)
local settingsGen = assignment.generation
for _, change in ipairs({
    function() conf.models = { "agenty_traffic_fixture" } end,
    function() conf.weights = { agenty_traffic_fixture = 50 } end,
    function() conf.weights.agenty_traffic_fixture = 10 end,
    function() conf.smartSelection = true end,
}) do
    change()
    svc.settingsChanged()
    local _, updated = lastAssignment()
    assert(updated.generation > settingsGen and not updated.catalogConfirmed and #updated.lastSnapshot == 0)
    settingsGen = updated.generation
    svc.settingsChanged()
    local _, unchanged = lastAssignment()
    assert(unchanged.generation == settingsGen, "unchanged model settings do not rebuild the generation")
end
clock = clock + 1
for seq = 1, 8 do
    local row = { seq, -9000000, -9000000, 0, 0, 0 }
    packets = {}
    send(1, settingsGen, seq, 1, 2, { row })
    assert(#packets == 0, "an incomplete snapshot must not relay")
    send(1, settingsGen, seq, 2, 2, { { 100, -9000000, -9000000, 0, 0, 0 } })
    assert(#packets == 1 and packets[1][2]:find(encode(row), 1, true), "relays complete snapshot " .. seq)
end
packets = {}
local ninth = { 9, -9000000, -9000000, 0, 0, 0 }
send(1, settingsGen, 9, 1, 1, { ninth })
assert(#packets == 0 and svc.getSnapshot()[8], "drops the ninth complete snapshot in the same second")
clock = clock + 1
send(1, settingsGen, 9, 1, 1, { ninth })
assert(#packets == 1 and svc.getSnapshot()[9], "resumes relay in the next second")

local catalog = { { model = "simple_traffic", config = "bastion_taxi", weight = 100 } }
callbacks.ghostTrafficCatalog({ senderID = 1, sender = players[1] }, settingsGen, catalog)
local outerRow = { 10, -8993750, -9000000, 0, 0, 0 } -- 625 m from the host focus
packets = {}
send(1, settingsGen, 10, 1, 1, { outerRow })
assert(#packets == 1 and not packets[1][2]:find(encode(outerRow), 1, true))

conf.ghostSpawnRadius, conf.ghostPromoteDist, conf.ghostMaxGhosts = 600, 135, 30
conf.ghostGhostsPerPlayer, conf.ghostRealPerPlayer, conf.ghostMaxRealVehicles = 15, 2, 4
conf.ghostRealPoolSize = 20
conf.ghostLampScale, conf.ghostLampDist = 80, 225
conf.ghostAggression, conf.ghostOvertake, conf.ghostMinDist = 0.65, 0, 140
conf.ghostAutoDistribute = true
svc.settingsChanged()
local updated
for i = #messages, 1, -1 do
    if messages[i][2] == "ghostTrafficState" then updated = messages[i][3]; break end
end
assert(updated.generation == settingsGen and not updated.reset and updated.catalogConfirmed)
assert(updated.settings.ghostAutoDistribute == true and updated.settings.ghostRealPoolSize == 20)
assert(updated.catalog[1].config == "bastion_taxi")
for key, value in pairs(svc.getConfig()) do
    if key:match("^ghost") then assert(updated.settings[key] == value, key) end
end
packets = {}
send(1, settingsGen, 11, 1, 1, { outerRow })
assert(#packets == 1 and packets[1][2]:find(encode(outerRow), 1, true), "625 m is inside the enlarged AOI")

conf.ghostAllowServices = false
svc.settingsChanged()
local _, filtered = lastAssignment()
assert(filtered.generation > settingsGen and not filtered.catalogConfirmed and #filtered.lastSnapshot == 0)
assert(filtered.settings.ghostAllowServices == false and filtered.settings.ghostSpawnRadius == 600)
do
    conf.ghostMaxGhosts = 1000
    svc.settingsChanged()
    clock = clock + 1
    local largeGen = filtered.generation
    local ids, chunks = {}, {}
    for i = 1, 1000 do
        local part = math.ceil(i / 50)
        local chunk = chunks[part] or {}
        local id = 2147483647 - i
        chunk[#chunk + 1] = { id, -9000000, -9000000, 359, 1000, 1 }
        chunks[part], ids[i] = chunk, id
    end
    packets = {}
    for part, chunk in ipairs(chunks) do
        send(1, largeGen, 1, part, 20, chunk)
        if part < 20 then assert(not next(svc.getSnapshot()) and #packets == 0) end
    end
    assert(#packets == 20 and svc.getSnapshot()[ids[1000]], "relay accepts 1000 rows in 20 bounded packets")
    for _, id in ipairs(ids) do assert(svc.getSnapshot()[id], id) end
    local complete = svc.getSnapshot()
    for part, chunk in ipairs(chunks) do send(1, largeGen, 2, part, 21, chunk) end
    send(1, largeGen, 2, 21, 21, { { 1, -9000000, -9000000, 0, 0, 1 } })
    assert(svc.getSnapshot() == complete and #packets == 20, "a 21-part frame cannot replace the snapshot")
end
svc.onPlayerDisconnect(1)
assert(not next(svc.getSnapshot()))
do
    conf.ghostMaxGhosts = 2
    svc.settingsChanged()
    connect(1)
    connect(3)
    local host, assigned = lastAssignment()
    local generation = assigned.generation
    local one, two, three = { 1, 100, 0, 90, 50, 1 }, { 2, 200, 0, 90, 50, 1 }, { 3, 300, 0, 90, 50, 1 }
    assert(host == 1)
    send(host, generation, 1, 1, 1, { one, two })
    assert(svc.setGhostMode(1, "REAL"))
    local accepted = svc.getSnapshot()
    for seq = 2, 11 do
        clock = clock + 1
        packets = {}
        send(host, generation, seq, 1, 1, { two, three })
        assert(svc.getSnapshot() == accepted and accepted[1].mode == "REAL" and #packets == 0,
            "a frame exceeding the budget after reconciliation is rejected in full")
        svc.onSlowUpdate()
    end
    local nextHost, nextAssigned = lastAssignment()
    assert(nextHost == 3 and nextAssigned.generation > generation,
        "only an accepted frame can extend the ten-second host deadline")
end
do
    svc.onMapChanged()
    conf.ghostMaxGhosts, conf.ghostAutoDistribute = 4, false
    svc.settingsChanged()
    connect(1)
    local host, assigned = lastAssignment()
    local generation = assigned.generation
    local one, two, three, four = { 1, 100, 0, 90, 50, 1 }, { 2, 200, 0, 90, 50, 1 },
        { 3, 300, 0, 90, 50, 1 }, { 4, 400, 0, 90, 50, 1 }
    send(host, generation, 1, 1, 1, { one, two, three, four })
    assert(svc.setGhostMode(1, "REAL"))
    conf.ghostMaxGhosts = 0
    svc.settingsChanged()
    packets = {}
    send(host, generation, 2, 1, 1, { two, three })
    local reduced = svc.getSnapshot()
    assert(#packets > 0 and reduced[1].mode == "REAL" and reduced[2] and reduced[3] and not reduced[4],
        "a decreasing manual snapshot is relayed while still over the new limit")
    packets = {}
    send(host, generation, 3, 1, 1, { two, four })
    assert(#packets == 0 and svc.getSnapshot() == reduced, "an over-limit snapshot must decrease the ghost count")
    send(host, generation, 4, 1, 1, {})
    assert(svc.getSnapshot()[1].mode == "REAL" and not svc.getSnapshot()[2] and not svc.getSnapshot()[3],
        "the zero limit preserves REAL")
end
do
    svc.onMapChanged()
    conf.ghostAutoDistribute = true
    conf.ghostMaxGhosts, conf.ghostSpawnRadius = 120, 600
    svc.settingsChanged()
    local secondX = 10
    MP.GetPositionRaw = function(pid)
        return { pos = { pid == 2 and secondX or 0, 0, 0 } }, ""
    end
    connect(1)
    connect(2)
    local host, assigned = lastAssignment()
    assert(host == 1)
    local generation = assigned.generation

    local function relay(seq, chunks)
        packets = {}
        local calls, originalStringify = 0, utils_json.stringifyRaw
        utils_json.stringifyRaw = function(value)
            calls = calls + 1
            return originalStringify(value)
        end
        local ok, err = pcall(function()
            for part, chunk in ipairs(chunks) do send(host, generation, seq, part, #chunks, chunk) end
        end)
        utils_json.stringifyRaw = originalStringify
        assert(ok, err)

        local received = { [1] = {}, [2] = {} }
        for _, packet in ipairs(packets) do
            local parts = received[packet[1]]
            parts[#parts + 1] = packet[2]
        end
        return received, calls
    end

    local chunks, expected = { {}, {} }, {}
    for id = 1, 60 do
        local chunk = chunks[math.ceil(id / 50)]
        local row = { id, id * 10, 0, 90, 50, 1 }
        chunk[#chunk + 1], expected[id] = row, row
    end
    for seq = 1, 2 do
        expected[1][3] = seq
        local received, calls = relay(seq, chunks)
        assert(#received[1] == #chunks and #received[2] == #chunks)
        local seen, total = {}, 0
        for part, data in ipairs(received[1]) do
            assert(data == received[2][part], "identical AOIs receive identical bytes for every part")
            local header = encode({ "snapshot", generation, seq, part, #chunks }):sub(1, -2) .. ","
            assert(data:sub(1, #header) == header, "each part carries the current sequence and part numbers")
            for row in data:sub(#header + 1):gmatch("%[([^%[%]]+)%]") do
                local id = tonumber(row:match("^%d+"))
                assert(expected[id] and not seen[id] and "[" .. row .. "]" == encode(expected[id]))
                seen[id], total = true, total + 1
            end
        end
        assert(total == #expected, "both players receive the full AOI")
        assert(calls == #chunks, "identical multi-part AOIs are serialized once per sequence")
    end

    secondX = 2000
    svc.refreshFoci()
    local first = { 1, 8100, 0, 90, 50, 1 }
    local second = { 2, 11900, 0, 90, 50, 1 }
    local outside = { 3, 8101, 0, 90, 50, 1 }
    local received, calls = relay(3, { { first, second, outside } })
    assert(#received[1] == 1 and received[1][1] == encode({ "snapshot", generation, 3, 1, 1, { first } }))
    assert(#received[2] == 1 and received[2][1] == encode({ "snapshot", generation, 3, 1, 1, { second } }))
    assert(calls == 2, "different AOIs of equal size are serialized separately")

    received, calls = relay(4, { { outside } })
    local empty = encode({ "snapshot", generation, 4, 1, 1, {} })
    assert(#received[1] == 1 and received[1][1] == empty)
    assert(#received[2] == 1 and received[2][1] == empty)
    assert(calls == 1, "both empty AOIs share one empty snapshot part")
    MP.GetPositionRaw = originalGetPos
end
do
    svc.onMapChanged()
    local player = players[1]
    player.vehicles, player.currentVehicle = { [1] = {}, [2] = {} }, 2
    local unavailable = {}
    MP.GetPositionRaw = function(_, vid)
        if unavailable[vid] then return nil, "unavailable" end
        return { pos = { vid * 1000, 0, 0 } }, ""
    end
    connect(1)
    local host, assigned = lastAssignment()
    assert(host == 1)
    local generation = assigned.generation

    local function expectFocus(suffix)
        packets = {}
        svc.onSlowUpdate()
        assertFocus(suffix)
    end

    local rows = { { 1, 10000, 0, 0, 0, 1 }, { 2, 20000, 0, 0, 0, 1 } }
    local function expectAOI(seq, expected)
        packets = {}
        send(1, generation, seq, 1, 1, rows)
        assert(#packets == 1 and packets[1][1] == 1)
        assert(packets[1][2] == encode({ "snapshot", generation, seq, 1, 1, expected }),
            "the relayed AOI must use the same focus as the host")
    end

    expectFocus("[[1,2000,0]]]")
    expectAOI(1, { rows[2] })

    player.vehicles[2].isAi = true
    expectFocus("[[1,1000,0]]]")
    player.vehicles[2].isAi = nil
    player.currentVehicle = 3
    expectFocus("[[1,1000,0]]]")
    player.currentVehicle = 2
    unavailable[2] = true
    expectFocus("[[1,1000,0]]]")

    unavailable[1] = true
    clock = clock + 9
    expectFocus("[[1,1000,0]]]")
    expectAOI(2, { rows[1] })
    clock = clock + 1
    expectFocus("[[1,1000,0]]]")
    clock = clock + 1
    expectFocus("[]]")
    expectAOI(3, rows)

    player.vehicles, player.currentVehicle = { [0] = {} }, nil
    MP.GetPositionRaw = originalGetPos
end

-- Issue #222: ghostSnapshotFlags, mixed 6/7-element rows, and catalog cap reset behavior.
do
    local pid, assign = lastAssignment()
    assert(pid and assign and assign.ghostSnapshotFlags == true, "HostAssign must advertise ghostSnapshotFlags = true")
    local lastState
    for i = #messages, 1, -1 do
        if messages[i][2] == "ghostTrafficState" then lastState = messages[i][3]; break end
    end
    assert(lastState and lastState.ghostSnapshotFlags == true, "ghostTrafficState must advertise ghostSnapshotFlags = true")

    local gen = assign.generation
    packets = {}
    send(pid, gen, 100, 1, 1, {
        { 501, 1000, 0, 0, 10, 1 },
        { 502, 1010, 0, 0, 10, 1, 5 },
        { 503, 1020, 0, 0, 10, 1, 0 },
        { 504, 1030, 0, 0, 10, 1, 8 },
    })
    local snap = svc.getSnapshot()
    assert(snap[501] and snap[501].pose[7] == nil, "6-element legacy row accepted")
    assert(snap[502] and snap[502].pose[7] == 5, "7-element row with valid flags 1..7 kept")
    assert(snap[503] and snap[503].pose[7] == nil, "flags 0 dropped safely")
    assert(snap[504] and snap[504].pose[7] == nil, "invalid flags >7 dropped safely")

    -- 8-element row must be rejected completely
    send(pid, gen, 101, 1, 1, {
        { 505, 1040, 0, 0, 10, 1, 3, 1 },
    })
    assert(svc.getSnapshot()[505] == nil, "8-element row rejected")

    -- Locked REAL pose must not be overwritten by new flags
    assert(svc.setGhostMode(502, "REAL"))
    send(pid, gen, 102, 1, 1, {
        { 502, 9999, 0, 0, 99, 1, 2 },
    })
    assert(svc.getSnapshot()[502].pose[2] == 1010 and svc.getSnapshot()[502].pose[7] == 5)

    -- Live toggles do NOT reset generation
    local beforeGen = assign.generation
    conf.ghostGreenWave = false
    conf.ghostLaneOffset = false
    conf.ghostMainRoadPriority = false
    conf.ghostOvertake = 0.5
    conf.ghostEmissiveLights = true
    conf.ghostBodyMotion = true
    conf.ghostPlayerReaction = true
    conf.ghostNightDensityPct = 70
    svc.settingsChanged()
    local _, afterLive = lastAssignment()
    assert(afterLive.generation == beforeGen, "live toggles must not reset generation")

    -- Changing ghostCatalogCap resets generation once (reset() bumps gen, onSlowUpdate assigns new host)
    conf.ghostCatalogCap = 10
    svc.settingsChanged()
    local _, afterCap = lastAssignment()
    assert(afterCap.generation > beforeGen, "changing ghostCatalogCap must reset generation")
    assert(afterCap.catalogConfirmed == false, "catalog must be unconfirmed after cap reset")
    assert(afterCap.settings.ghostCatalogCap == 10)
    -- Re-running settingsChanged with unchanged cap does not reset again
    svc.settingsChanged()
    local _, afterSameCap = lastAssignment()
    assert(afterSameCap.generation == afterCap.generation, "unchanged ghostCatalogCap must not reset again")
end
conf.backend = "native"
svc.settingsChanged()
assert(not svc.isActive() and not svc.rejectModeEvent("raceStart", ctx))
print("ghost traffic server regression PASS")
