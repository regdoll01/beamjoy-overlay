-- Avalanche server lifecycle regressions. Run from the repository root:
--   luajit tests/avalanche_lifecycle_regression.lua
local scheduled, sent, players, errorLogs, infoLogs = {}, {}, {}, {}, {}
LogError = function(message) errorLogs[#errorLogs + 1] = message end
LogInfo = function(message) infoLogs[#infoLogs + 1] = message end
local mockTime = 100
os.time = function() return mockTime end
local function settleProps() mockTime = mockTime + 5 end
local nextUUID = 0
local nextTestVID = 10000
local spawnDataToParse

table.deepcopy = table.deepcopy or function(value, seen)
    if type(value) ~= "table" then return value end
    seen = seen or {}
    if seen[value] then return seen[value] end
    local out = {}
    seen[value] = out
    for key, item in pairs(value) do out[table.deepcopy(key, seen)] = table.deepcopy(item, seen) end
    return setmetatable(out, getmetatable(value))
end

services_core = { data = { MaxCars = 20 }, getCurrentMap = function() return "west_coast_usa" end }
dao_activity = { get = function() return nil end }
services_players = {
    players = {
        find = function(_, predicate)
            for _, player in ipairs(players) do if predicate(player) then return player end end
        end,
    },
    publicView = function(player) return player end,
}
local vehicleMapMethods = {}
local vehicleMapMeta = { __index = vehicleMapMethods }
function vehicleMapMethods:filter(predicate)
    local result = setmetatable({}, vehicleMapMeta)
    for key, vehicle in pairs(self) do
        if predicate(vehicle, key) then result[key] = vehicle end
    end
    return result
end
function vehicleMapMethods:length()
    local count = 0
    for _ in pairs(self) do count = count + 1 end
    return count
end
MP = { GetPlayerName = function(id) return "Player " .. tostring(id) end }
utils_json = { parse = function() return spawnDataToParse end }
services_config = { data = { AllowWalking = true } }
services_groups = {
    data = { { name = "default", vehicleCap = 1 } },
    getGroupIndex = function() return 1 end,
}
communications_tx = {
    ALL_PLAYERS = "all",
    sendToPlayer = function(target, event, payload)
        sent[#sent + 1] = { target = target, event = event, payload = payload }
    end,
}
local handlers = {}
communications_rx = { addHandler = function(name, handler) handlers[name] = handler end }
services_permissions = { hasAllPermissions = function() return true end }
BJ_PERMISSIONS = { EditAvalancheArenas = "EditAvalancheArenas" }
utils_async = { delayTask = function(callback, _, key)
    for _, task in ipairs(scheduled) do
        if key and task.key == key and not task.cancelled then task.cancelled = true end
    end
    scheduled[#scheduled + 1] = { callback = callback, key = key, cancelled = false }
end }
UUID = function() nextUUID = nextUUID + 1; return "avalanche-test-" .. nextUUID end

for id = 1, 4 do
    local player = {
        playerID = id,
        playerName = "Player " .. id,
        group = "default",
        vehicles = setmetatable({ [100 + id] = { vehicleID = 100 + id, jbeam = "pickup" } }, vehicleMapMeta),
    }
    players[#players + 1] = player
    services_players.players[player.playerName] = player
end

local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
package.path = testsDir .. "/../BeamJoyServer/?.lua;" .. package.path
local servicesDir = testsDir .. "/../BeamJoyServer/services/"
utils_activityBounds = dofile(testsDir .. "/../BeamJoyServer/utils/activityBounds.lua")
services_avalancheCatalog = require("services/avalancheCatalog")
services_vehicles = dofile(servicesDir .. "vehicles.lua")
services_avalancheGrid = dofile(servicesDir .. "avalancheGrid.lua")
local service = dofile(servicesDir .. "avalanche.lua")
local grid = services_avalancheGrid
services_avalanche = service

do
    local render
    for index = 1, 60 do
        local name, value = debug.getupvalue(grid.avalanchePropsReady, index)
        if not name then break end
        if name == "propDiagnosticText" then render = value; break end
    end
    assert(type(render) == "function")
    local rendered = render({ code = "prop_cycle_reset_timeout", context = {
        stage = "cycle_reset_ack_pending", cycle = 2, vid = 75903, resetAck = false,
        pos = { x = 1, y = 2, z = 3 }, surfaceZ = 2.9, z = 3.58, speed = 0, delta = 0,
    } })
    for _, field in ipairs({ "stage=cycle_reset_ack_pending", "cycle=2", "vid=75903",
        "resetAck=false", "pos=1.000,2.000,3.000", "surfaceZ=2.9", "z=3.58",
        "speed=0", "delta=0" }) do
        assert(rendered:find(field, 1, true), field)
    end
    assert(not render({ code = "prop_cycle_reset_timeout", context = {
        pos = { x = 0 / 0, y = 2, z = 3 }, speed = math.huge,
    } }):find("pos=", 1, true))
end

local function context(id)
    return { senderID = id, sender = { playerName = "Player " .. id }, time = os.time() }
end
local function hasInfoLog(fragment)
    for _, message in ipairs(infoLogs) do
        if message:find(fragment, 1, true) then return true end
    end
    return false
end
local function lastMessage(event, target)
    for i = #sent, 1, -1 do
        local message = sent[i]
        if message.event == event and (target == nil or message.target == target) then return message.payload end
    end
end
local function state(target)
    return lastMessage("avalancheState", target)
end
local function checkSnapshotFoundation(snapshot)
    assert(snapshot.snapshotVersion == 1 and type(snapshot.propCounts) == "table")
    assert(type(snapshot.participantReadyCount) == "number"
        and type(snapshot.participantTotalCount) == "number")
    assert(snapshot.participantReadyCount <= snapshot.participantTotalCount)
    assert(snapshot.propCounts.planned >= snapshot.propCounts.registered
        and snapshot.propCounts.registered >= snapshot.propCounts.ready
        and snapshot.propCounts.ready >= snapshot.propCounts.released)
    assert(snapshot.countdownEndsAt == nil or snapshot.phase == "COUNTDOWN")
    assert(snapshot.phase == "INACTIVE" or type(snapshot.phaseStartedAt) == "number")
    assert(snapshot.statusReason == nil or type(snapshot.statusReason) == "string"
        and #snapshot.statusReason <= 160)
end
local leaveHandler = function(ctxt, sessionId, generation)
    if generation == nil then
        for _, participant in ipairs((state(ctxt.senderID) or {}).participants or {}) do
            if participant.playerID == ctxt.senderID then generation = participant.membershipGeneration end
        end
    end
    return handlers._avalancheLeave(ctxt, sessionId, generation)
end
local function confirmCleanup(id)
    local snapshot = state(id)
    assert(snapshot.awaitingCleanup and snapshot.cleanupTicket)
    for vid, vehicle in pairs(players[id].vehicles) do
        if vehicle.jbeam == "rocks" or vehicle.jbeam == "steel_coil" then players[id].vehicles[vid] = nil end
    end
    handlers.avalancheCleanupReady(context(id), snapshot.cleanupSessionId, snapshot.cleanupRound, snapshot.cleanupTicket)
    return snapshot.cleanupTicket
end
local function check(label, condition)
    assert(condition, "FAIL " .. label)
    print("PASS " .. label)
end
local testedVIDOwnershipContracts = false
local duplicateVIDReadinessFixture
local function playerStatus(snapshot, id)
    for _, participant in ipairs(snapshot.participants or {}) do
        if participant.playerID == id then return participant.status end
    end
end
local function propsReady(id, sessionId, round, ready, diagnostic)
    local snapshot = state(id)
    handlers.avalanchePropsReady(context(id), sessionId, round, ready, diagnostic,
        snapshot and snapshot.epoch, snapshot and snapshot.poolGeneration)
end
local function startReady(id, sessionId, round)
    local snapshot = state(id)
    handlers.avalancheStartReady(context(id), sessionId, round, snapshot and snapshot.epoch)
end
local function membershipGeneration(target)
    for _, participant in ipairs((state(target) or {}).participants or {}) do
        if participant.playerID == target then return participant.membershipGeneration end
    end
end
local function nativeRockSpawn(ownerID, vid, rockPart)
    return { jbm = "rocks", vid = vid, pid = ownerID,
        vcf = { model = "rocks", mainPartName = "rocks", parts = { rocks = rockPart }, paints = {} } }
end
local function nativePlannedSpawn(item, vid)
    local entry = services_avalancheCatalog.find(item.model, item.config)
    return { jbm = item.model, vid = vid, pid = item.ownerID,
        vcf = { model = item.model, mainPartName = entry.mainPartName or item.model,
            parts = { [entry.partSlot] = entry.partName }, paints = {} } }
end

local function registerPlannedProps(snapshot)
    local assigned = {}
    local testedSpawnCap = false
    for _, item in ipairs(snapshot.poolPlan or {}) do
        local owner = players[item.ownerID]
        nextTestVID = nextTestVID + 1
        local vid = nextTestVID
        local function spawnWith(data)
            spawnDataToParse = data
            return services_vehicles.onVehicleSpawn(item.ownerID, vid, "{}")
        end
        local nativeProp = nativePlannedSpawn(item, vid)
        if not testedSpawnCap then
            testedSpawnCap = true
            local function checkCap(label, data)
                check(label, spawnWith(data) == 1 and item.status == "PLANNED"
                    and item.networkVID == nil and owner.vehicles[vid] == nil)
            end
            checkCap("empty native parts with no config name follow vehicleCap", nativeRockSpawn(item.ownerID, vid))
            checkCap("rejected rocks_5 follows vehicleCap", nativeRockSpawn(item.ownerID, vid, "rocks_5"))
            checkCap("default rocks_1 follows vehicleCap", nativeRockSpawn(item.ownerID, vid, "rocks_1"))
            checkCap("non-string rocks part follows vehicleCap", nativeRockSpawn(item.ownerID, vid, 2))

            local conflict = nativeRockSpawn(item.ownerID, vid, "rocks_5")
            conflict.configName = "rock2"
            checkCap("conflict between explicit name and catalog part follows vehicleCap", conflict)
            conflict.vcf.parts.rocks = "rocks_2"
            conflict.vcf.configurationName = "rock7"
            checkCap("conflicting explicit names follow vehicleCap despite a recognized part", conflict)

            local wrongModel = nativeRockSpawn(item.ownerID, vid, "rocks_2")
            wrongModel.vcf.model = "pickup"
            checkCap("native vcf.model mismatch follows vehicleCap", wrongModel)
            wrongModel.vcf.model, wrongModel.vcf.mainPartName = "rocks", "pickup"
            checkCap("native vcf.mainPartName mismatch follows vehicleCap", wrongModel)
        end
        if not testedVIDOwnershipContracts and item.index == 1 then
            local baselineVID = 101
            local baselineRock = owner.vehicles[baselineVID]
            assert(baselineRock and baselineRock.jbeam == "rocks", "baseline rock belongs to the first pool owner")
            spawnDataToParse = nativeRockSpawn(item.ownerID, baselineVID, "rocks_2")
            check("existing baseline rock cannot claim an assigned slot",
                services_vehicles.onVehicleSpawn(item.ownerID, baselineVID, "{}") == 1
                    and owner.vehicles[baselineVID] == baselineRock
                    and item.status == "PLANNED" and item.networkVID == nil)
        end
        local accepted = spawnWith(nativeProp)
        assert(accepted == nil and tonumber(item.networkVID) == vid and item.status == "REGISTERED",
            "native planned prop without config names passes vehicleCap and registers (owner=" .. tostring(item.ownerID)
                .. ", index=" .. tostring(item.index) .. ", planStatus=" .. tostring(item.status) .. ")")
        if testedSpawnCap and item.index == 1 and not testedVIDOwnershipContracts then
            local otherOwnerSlot, sameOwnerSlot
            for _, candidate in ipairs(snapshot.poolPlan) do
                if candidate ~= item and tonumber(candidate.ownerID) ~= tonumber(item.ownerID) then
                    otherOwnerSlot = otherOwnerSlot or candidate
                end
                if candidate ~= item and tonumber(candidate.ownerID) == tonumber(item.ownerID) then
                    sameOwnerSlot = sameOwnerSlot or candidate
                end
            end
            assert(otherOwnerSlot and sameOwnerSlot
                and tonumber(otherOwnerSlot.ownerID) ~= tonumber(item.ownerID)
                and tonumber(sameOwnerSlot.ownerID) == tonumber(item.ownerID),
                "regression plan must include different-owner and same-owner slots")
            testedVIDOwnershipContracts = true
            if otherOwnerSlot then
                otherOwnerSlot.networkVID, otherOwnerSlot.epoch, otherOwnerSlot.status = vid, snapshot.epoch, "REGISTERING"
                local crossPayload = nativePlannedSpawn(otherOwnerSlot, vid)
                spawnDataToParse = crossPayload
                assert(utils_json.parse("{}") == crossPayload, "cross-owner spawn fixture returns its exact payload")
                local crossOwner = services_vehicles.onVehicleSpawn(otherOwnerSlot.ownerID, vid, "{}")
                otherOwnerSlot.networkVID, otherOwnerSlot.epoch, otherOwnerSlot.status = nil, nil, "PLANNED"
                check("equal numeric VIDs register for different owners", crossOwner == nil
                    and tonumber(item.networkVID) == vid and players[otherOwnerSlot.ownerID].vehicles[vid] ~= nil)
                players[otherOwnerSlot.ownerID].vehicles[vid] = nil
            end
            sameOwnerSlot.networkVID, sameOwnerSlot.epoch, sameOwnerSlot.status = vid, snapshot.epoch, "REGISTERING"
            local firstRegistration = owner.vehicles[vid]
            local previousCap = services_groups.data[1].vehicleCap
            services_groups.data[1].vehicleCap = 10
            local freeCap = owner.vehicles:length() < services_groups.data[1].vehicleCap
            local duplicateVID = spawnWith(nativeProp)
            services_groups.data[1].vehicleCap = previousCap
            sameOwnerSlot.networkVID, sameOwnerSlot.epoch, sameOwnerSlot.status = nil, nil, "PLANNED"
            local selectedPart = services_avalancheCatalog.find(item.model, item.config)
            check("exact assigned config alone receives the planned vehicleCap exception",
                owner.vehicles[vid] ~= nil and owner.vehicles[vid].jbeam == item.model
                    and owner.vehicles[vid].parts[selectedPart.partSlot] == selectedPart.partName)
            check("same-owner duplicate VID is rejected without losing first registration",
                freeCap and duplicateVID ~= nil and owner.vehicles[vid] == firstRegistration)
            duplicateVIDReadinessFixture = { ownerID = item.ownerID, slot = sameOwnerSlot,
                vid = vid, epoch = snapshot.epoch }
        end
        assigned[item.ownerID] = true
    end
    if duplicateVIDReadinessFixture then
        local fixture = duplicateVIDReadinessFixture
        local originalVID, originalEpoch, originalStatus = fixture.slot.networkVID,
            fixture.slot.epoch, fixture.slot.status
        fixture.slot.networkVID, fixture.slot.epoch, fixture.slot.status = fixture.vid, fixture.epoch, "REGISTERING"
        propsReady(fixture.ownerID, snapshot.sessionId, snapshot.round, true)
        check("pool readiness rejects duplicate planned VIDs for one owner",
            state(fixture.ownerID).propsReady ~= true)
        fixture.slot.networkVID, fixture.slot.epoch, fixture.slot.status = originalVID, originalEpoch, originalStatus
        duplicateVIDReadinessFixture = nil
    end
    for ownerID in pairs(assigned) do
        local generation = state(ownerID).poolGeneration
        nextTestVID = nextTestVID + 1
        spawnDataToParse = nativeRockSpawn(ownerID, nextTestVID, "rocks_2")
        check("an extra native rocks_2 cannot exceed the owner's assigned plan",
            services_vehicles.onVehicleSpawn(ownerID, nextTestVID, "{}") == 1
                and players[ownerID].vehicles[nextTestVID] == nil and state(ownerID).poolGeneration == generation)
        propsReady(ownerID, snapshot.sessionId, snapshot.round, true)
    end
end
local function beginRound(id, sessionId, readyIDs)
    handlers.avalancheStart(context(id), sessionId)
    local snapshot = state(id)
    check("host starts preparation", snapshot.phase == "PREPARING")
    checkSnapshotFoundation(snapshot)
    check("preparation counts only planned slots", snapshot.propCounts.planned == #snapshot.poolPlan
        and snapshot.propCounts.registered == 0 and snapshot.countdownEndsAt == nil)
    check("server plan carries each pool slot and multiple owners",
        #snapshot.poolPlan == snapshot.poolSize and #snapshot.propOwners > 0)
    if snapshot.trackId == "Bumps" then
        local verified = true
        for _, item in ipairs(snapshot.poolPlan) do
            if item.model == "rocks" and item.config == "rock2" then verified = false end
        end
        check("Bumps plan excludes unverified rock2", verified)
    end
    local producerPlanLog = infoLogs[#infoLogs]
    local planLogged = producerPlanLog and producerPlanLog:find("code=pool_plan_produced", 1, true)
        and producerPlanLog:find("poolSize=" .. tostring(snapshot.poolSize), 1, true)
    for index, item in ipairs(snapshot.poolPlan) do
        planLogged = planLogged and producerPlanLog:find(table.concat({ tostring(index), "idx=" .. tostring(item.index),
            "owner=" .. tostring(item.ownerID), "model=" .. tostring(item.model),
            "config=" .. tostring(item.config) }, ","), 1, true) ~= nil
    end
    local lastError = errorLogs[#errorLogs]
    check("server logs producer plan through LogInfo with fields needed for client validation",
        planLogged == true and (not lastError or not lastError:find("code=pool_plan_produced", 1, true)))
    registerPlannedProps(snapshot)
    snapshot = state(id)
    checkSnapshotFoundation(snapshot)
    check("registered slots are counted from native registration", snapshot.propCounts.registered == #snapshot.poolPlan)
    local allReady = readyIDs
    if not allReady then
        allReady = {}
        for _, participant in ipairs(snapshot.participants) do allReady[#allReady + 1] = participant.playerID end
    end
    for _, readyID in ipairs(allReady) do
        startReady(readyID, sessionId, snapshot.round)
    end
    check("pool and participant barrier starts countdown", state(id).phase == "COUNTDOWN")
    checkSnapshotFoundation(state(id))
    check("countdown publishes its single deadline and ready barrier", state(id).countdownEndsAt ~= nil
        and state(id).participantReadyCount == #allReady)
    return #scheduled, snapshot.round
end
local function finishCountdown(taskIndex)
    local task = scheduled[taskIndex]
    if not task.cancelled then task.callback() end
end
local function runTask(key)
    for i = #scheduled, 1, -1 do
        local task = scheduled[i]
        if task.key == key and not task.cancelled then return task.callback() end
    end
    error("scheduled task not found: " .. key)
end
local function startRound(id, sessionId)
    local taskIndex, round = beginRound(id, sessionId)
    finishCountdown(taskIndex)
    checkSnapshotFoundation(state(id))
    check("active phase clears countdown deadline", state(id).phase == "ACTIVE"
        and state(id).countdownEndsAt == nil and state(id).phaseStartedAt == mockTime)
    return round
end

grid.onInit()
service.onInit()
handlers._avalancheLeave = handlers.avalancheLeave
handlers.avalancheLeave = leaveHandler
handlers.avalancheCreate(context(1), "Bumps")
local initialState = state(1)
checkSnapshotFoundation(initialState)
check("lobby foundation starts with zero real prop slots and participants", initialState.phaseStartedAt == mockTime
    and initialState.propCounts.planned == 0 and initialState.participantReadyCount == 0
    and initialState.participantTotalCount == 1 and initialState.countdownEndsAt == nil)
assert(initialState.propCatalog and #initialState.propCatalog >= 6, "catalog is included in session state")
check("snapshot preserves the ordered reset whitelist", type(initialState.resetWhitelist) == "table"
    and table.concat(initialState.resetWhitelist, ",") == "rocks,Puck,steel_coil,tirestacks,ball,blockwall,engine_props")
assert(initialState.poolSize == 4 and initialState.difficulty == "medium"
    and initialState.releaseInterval == 3,
    "new lobby starts with the owner-approved four-prop pool")
assert(initialState.difficulties.medium.poolSize == 8 and initialState.difficulties.hard.poolSize == 12
    and initialState.difficulties.extreme == nil, "only game-checkable difficulty targets are published")
check("snapshot publishes catalog pool and interval bounds",
    initialState.poolSizeMin == services_avalancheCatalog.poolSizeMin
        and initialState.poolSizeMax == services_avalancheCatalog.poolSizeMax
        and initialState.intervalMin == services_avalancheCatalog.intervalMin
        and initialState.intervalMax == services_avalancheCatalog.intervalMax)
for _, difficulty in ipairs({ "easy", "medium", "hard" }) do
    for _, track in ipairs({ "Bumps", "Straight Up" }) do
        local props = assert(services_avalancheCatalog.getAllowedPropsForDifficulty(difficulty, track))
        local expected = { "rocks/rock7", "steel_coil/2ton_brass" }
        if difficulty ~= "easy" then expected[#expected + 1] = "steel_coil/2ton_alu" end
        if difficulty == "hard" and track == "Straight Up" then expected[#expected + 1] = "rocks/rock2" end
        check("difficulty props are deterministic on " .. track .. " for " .. difficulty, #props == #expected
            and (function()
                for i, entry in ipairs(props) do
                    if entry.model .. "/" .. entry.config ~= expected[i] then return false end
                end
                return true
            end)())
    end
end
for _, track in ipairs({ "Unknown Track" }) do
    local props = services_avalancheCatalog.getAllowedPropsForDifficulty("hard", track)
    check("hard catalog rejects missing or unknown track " .. tostring(track), props == nil)
end
check("hard catalog rejects nil track", services_avalancheCatalog.getAllowedPropsForDifficulty("hard", nil) == nil)
check("hard catalog rejects empty track", services_avalancheCatalog.getAllowedPropsForDifficulty("hard", "") == nil)
check("extreme catalog fails closed", services_avalancheCatalog.getAllowedPropsForDifficulty("extreme", "Straight Up") == nil)
do
    local propPool = require("services/avalanchePropPool")
    check("native spawn reservation rejects a missing player before looking up a baseline",
        propPool.reserveNativeSpawn({ phase = "PREPARING", propBaselines = {} }, nil, "rocks", {}, 7) == false)
    local plan = assert(propPool.buildPlan({ id = "catalog-plan", difficulty = "hard",
        trackId = "Straight Up", poolSize = 12, round = 1, epoch = 1 }, { { playerID = 1 } }))
    local hasRock2 = false
    for _, item in ipairs(plan) do
        if item.model == "rocks" and item.config == "rock2" then hasRock2 = true end
    end
    check("Straight Up hard pool plan includes verified rock2", hasRock2)
end
for _, candidate in ipairs({ { "rocks", "rock2", "rocks", "rocks_2" },
    { "rocks", "rock7", "rocks", "rocks_7" },
    { "steel_coil", "2ton_brass", "steel_coil_type", "steel_coil_brass" },
    { "steel_coil", "2ton_alu", "steel_coil_type", "steel_coil_aluminium" } }) do
    local model, config, slot, part = (table.unpack or unpack)(candidate)
    assert(services_avalancheCatalog.isAllowed(model, config), model .. "/" .. config .. " is allowed")
    local resolved, exact = services_avalancheGrid.resolvePropConfig(model, {
        vcf = { model = model, mainPartName = model, parts = { [slot] = part } },
    })
    assert(resolved == config and exact, model .. "/" .. config .. " resolves by part")
end
for _, candidate in ipairs({ { "rocks", "rock5" }, { "tirestacks", "4tires" },
    { "tirestacks", "6tires" }, { "rocks", "unknown" } }) do
    assert(not services_avalancheCatalog.isAllowed(candidate[1], candidate[2]),
        candidate[1] .. "/" .. candidate[2] .. " fails closed")
end
local wrongMainPartConfig, wrongMainPartExact = services_avalancheGrid.resolvePropConfig("tirestacks", {
    vcf = { model = "tirestacks", mainPartName = "unexpected_part", parts = { tirestack_type = "tirestack_02a" } },
})
assert(wrongMainPartConfig == nil and not wrongMainPartExact, "resolvePropConfig rejects unexpected mainPartName")
for _, candidate in ipairs({ { "4tires", "tirestack_02a" }, { "6tires", "tirestack_01a" } }) do
    local config, exact = services_avalancheGrid.resolvePropConfig("tirestacks", {
        vcf = { model = "tirestacks", mainPartName = "tirestack",
            parts = { tirestack_type = candidate[2] } },
    })
    assert(config == candidate[1] and exact, "tirestack alias resolves " .. candidate[1])
end
local noMainPartConfig, noMainPartExact = services_avalancheGrid.resolvePropConfig("rocks", {
    vcf = { model = "rocks", parts = { rocks = "rocks_7" } },
})
assert(noMainPartConfig == "rock7" and noMainPartExact, "missing mainPartName resolves by parts")
for _, candidate in ipairs({
    { "tirestacks", "4tires", "tirestacks", "tirestack_type", "tirestack_02a" },
    { "steel_coil", "rock2", "steel_coil", "steel_coil_type", "steel_coil_brass" },
}) do
    local config, exact = services_avalancheGrid.resolvePropConfig(candidate[1], {
        configName = candidate[2], vcf = { model = candidate[1], mainPartName = candidate[3],
            parts = { [candidate[4]] = candidate[5] } },
    })
    assert(config == nil and not exact, "configName/mainPartName mismatch fails closed")
end
local sessionId = state().sessionId
handlers.avalancheJoin(context(2), sessionId)
handlers.avalancheJoin(context(3), sessionId)
handlers.avalancheSetPool(context(2), sessionId, { difficulty = "hard", poolSize = 12, releaseInterval = 1.5 })
check("non-host cannot change lobby pool settings", state(1).poolSize == 4 and state(1).difficulty == "medium")
handlers.avalancheSetPool(context(1), sessionId, { difficulty = "hard", poolSize = 12, releaseInterval = 1.5 })
check("host can select a difficulty and its pool in the lobby",
    state(1).poolSize == 12 and state(1).releaseInterval == 1.5 and state(1).difficulty == "hard")
handlers.avalancheSetPool(context(1), sessionId, { difficulty = "extreme", poolSize = 16, releaseInterval = 1 })
check("unverified Extreme is rejected server-side and cannot change pool settings",
    state(1).errorCode == "invalid_pool_settings" and state(1).poolSize == 12
        and state(1).releaseInterval == 1.5 and state(1).difficulty == "hard")
handlers.avalancheSetPool(context(1), sessionId, { difficulty = "medium", poolSize = 8, releaseInterval = 3 })
check("medium pool preset restores its lobby defaults", state(1).poolSize == 8 and state(1).difficulty == "medium")

services_core.data.MaxCars = 1
handlers.avalancheStart(context(1), sessionId)
check("native MaxCars capacity rejects an oversized pool before preparation",
    state(1).phase == "LOBBY" and state(1).errorCode == "native_vehicle_capacity")
services_core.data.MaxCars = 20

spawnDataToParse = nativeRockSpawn(1, 104, "rocks_2")
check("native rocks_2 in LOBBY follows the ordinary vehicleCap",
    services_vehicles.onVehicleSpawn(1, 104, "{}") == 1 and players[1].vehicles[104] == nil)

-- Regression: a stale countdown callback from the old host must not activate the replacement round.
players[1].vehicles[101].jbeam = "rocks"
local oldTask, oldRound = beginRound(1, sessionId)
players[1].vehicles[101].jbeam = "pickup"
local oldHostMembership = membershipGeneration(1)
handlers.avalancheLeave(context(1), sessionId)
local afterCountdownLeave = state()
check("host leave during countdown returns to lobby", afterCountdownLeave.phase == "LOBBY")
check("countdown host leave promotes host", afterCountdownLeave.hostID == 2)
check("countdown host leave waits for replacement props", not afterCountdownLeave.propsReady
    and playerStatus(afterCountdownLeave, 2) == "WAITING")

handlers.avalancheStart(context(2), sessionId)
check("replacement host waits while old round props drain", state(2).errorCode == "prop_cleanup_pending")
confirmCleanup(2)
confirmCleanup(3)
settleProps()
handlers.avalancheStart(context(2), sessionId)
check("countdown host's detached cleanup still blocks after prop drain",
    state(2).errorCode == "prop_cleanup_pending" and state(1).phase == "INACTIVE")
confirmCleanup(1)
local newTask, newRound = beginRound(2, sessionId)
check("replacement countdown gets a new round generation", newRound == oldRound + 1)
finishCountdown(oldTask)
check("stale callback leaves replacement countdown intact",
    state().phase == "COUNTDOWN" and state().round == newRound and state().propsReady)
finishCountdown(newTask)
check("current callback activates replacement round", state().phase == "ACTIVE")

handlers.avalancheLeave(context(2), sessionId)
local afterLeave = state()
check("host leave during active round returns to lobby", afterLeave.phase == "LOBBY")
check("active host leave promotes remaining participant", afterLeave.hostID == 3)
check("host leave releases prop ownership", afterLeave.propOwnerID == false and not afterLeave.propsReady)
check("host leave resets participant state", playerStatus(afterLeave, 3) == "WAITING")
check("left host removed from lobby", playerStatus(afterLeave, 2) == nil)

confirmCleanup(3)
settleProps()
handlers.avalancheStart(context(3), sessionId)
check("active host's detached cleanup still blocks after prop drain", state(3).errorCode == "prop_cleanup_pending")
confirmCleanup(2)
local currentRound = startRound(3, sessionId)
check("promoted host can start next round", state().phase == "ACTIVE")
handlers.avalancheFinish(context(3), sessionId, newRound, 1200)
check("stale finish leaves the replacement round active", state().phase == "ACTIVE")
handlers.avalancheFinish(context(3), sessionId, currentRound, 1200)
check("finish records winner and results", state().phase == "RESULTS"
    and state().winner and state().winner.playerID == 3 and state().winnerTimeMs == 1200)
checkSnapshotFoundation(state())
check("results retain a phase timestamp without a countdown deadline",
    state().phaseStartedAt == mockTime and state().countdownEndsAt == nil)
handlers.avalancheReturnReady(context(3), sessionId, currentRound)
check("return acknowledgement keeps results visible until the display window ends", state().phase == "RESULTS")
handlers.avalancheStart(context(3), sessionId)
check("host cannot restart while the prior round is still in RESULTS", state().phase == "RESULTS")
mockTime = mockTime + 5
runTask("avalanche-results-" .. sessionId .. "-" .. currentRound)
check("confirmed return resets the same session to lobby", state().active == true and state().phase == "LOBBY")
handlers.avalancheJoin(context(1), sessionId)
local replacementMembership = membershipGeneration(1)
handlers._avalancheLeave(context(1), sessionId, oldHostMembership)
check("stale Leave cannot remove a rejoined member after a later round",
    replacementMembership ~= oldHostMembership and membershipGeneration(1) == replacementMembership)
handlers.avalancheLeave(context(1), sessionId)
confirmCleanup(1)
handlers.avalancheLeave(context(3), sessionId)
confirmCleanup(3)

settleProps()
handlers.avalancheCreate(context(1), "Bumps")
local lateSession = state().sessionId
handlers.avalancheJoin(context(2), lateSession)
local lateRound = startRound(1, lateSession)
handlers.avalancheFinish(context(1), lateSession, lateRound, 1000)
handlers.avalancheReturnReady(context(1), lateSession, lateRound)
mockTime = mockTime + 5
runTask("avalanche-results-" .. lateSession .. "-" .. lateRound)
check("late participant return does not replace the bounded timeout task", state().phase == "RESULTS")
handlers.avalancheReturnReady(context(2), lateSession, lateRound)
check("late return confirmation releases the same lobby after results display", state().phase == "LOBBY")
check("return and cleanup acknowledgements are independent",
    state(1).cleanupPending and state(1).awaitingCleanup and state(2).awaitingCleanup)
handlers.avalancheStart(context(1), lateSession)
check("late return does not permit start after the props drain has elapsed",
    state(1).phase == "LOBBY" and state(1).errorCode == "prop_cleanup_pending")
local firstTicket = confirmCleanup(1)
handlers.avalancheCleanupReady(context(1), lateSession, lateRound, firstTicket)
local secondTicket = state(2).cleanupTicket
handlers.avalancheCleanupReady(context(2), lateSession, lateRound - 1, secondTicket)
handlers.avalancheCleanupReady(context(2), "another-session", lateRound, secondTicket)
handlers.avalancheCleanupReady(context(3), lateSession, lateRound, secondTicket)
handlers.avalancheStart(context(1), lateSession)
check("a duplicate, stale or foreign cleanup ACK cannot release another participant",
    not state(1).awaitingCleanup and state(2).awaitingCleanup and state(1).cleanupPending
        and state(1).phase == "LOBBY")
confirmCleanup(2)
check("all participants see when cleanup is complete", not state(1).cleanupPending and not state(2).cleanupPending)
local ackSnapshot, peerSnapshot = state(1), state(2)
handlers.avalancheCleanupReady(context(1), lateSession, lateRound, firstTicket)
check("repeating an accepted ACK returns the current snapshot only to its sender",
    state(1).sequence > ackSnapshot.sequence and not state(1).cleanupPending
        and state(2) == peerSnapshot)
local _, cleanedRound = beginRound(1, lateSession)
check("only completed cleanup permits the next round", cleanedRound == lateRound + 1)
handlers.avalancheLeave(context(1), lateSession)
handlers.avalancheLeave(context(2), lateSession)
local nextTicket = state(1).cleanupTicket
handlers.avalancheCleanupReady(context(1), lateSession, lateRound, firstTicket)
handlers.avalancheCleanupReady(context(1), lateSession, cleanedRound, firstTicket)
check("a receipt from the prior round cannot release the new cleanup obligation",
    state(1).awaitingCleanup and state(1).cleanupRound == cleanedRound
        and state(1).cleanupTicket == nextTicket and nextTicket ~= firstTicket)
confirmCleanup(1)
confirmCleanup(2)

settleProps()
handlers.avalancheCreate(context(1), "Bumps")
local timeoutSession = state().sessionId
handlers.avalancheJoin(context(2), timeoutSession)
local timeoutRound = startRound(1, timeoutSession)
handlers.avalancheFinish(context(1), timeoutSession, timeoutRound, 1000)
local timeoutDeadline = mockTime + 5 + 20
mockTime = mockTime + 5
runTask("avalanche-results-" .. timeoutSession .. "-" .. timeoutRound)
check("missing return confirmation preserves RESULTS until timeout", state().phase == "RESULTS")
mockTime = timeoutDeadline
runTask("avalanche-return-timeout-" .. timeoutSession .. "-" .. timeoutRound)
check("missing return confirmation ends within the bounded timeout", state().active == false)
local bounds = { minX = 0, maxX = 2, minY = 10, maxY = 20, minZ = 250, maxZ = 260 }
check("timed-out results keep the slot reserved while connected clients clean up", grid.conflictsWithArenaBounds(bounds))
confirmCleanup(1)
grid.onPlayerDisconnect(2)
check("a disconnect releases the last detached cleanup and frees timed-out slot", not grid.conflictsWithArenaBounds(bounds))

settleProps()
handlers.avalancheCreate(context(1), "Bumps")
local repeatSession = state().sessionId
handlers.avalancheJoin(context(2), repeatSession)
local firstRepeatRound = startRound(1, repeatSession)
handlers.avalancheFinish(context(1), repeatSession, firstRepeatRound, 1000)
handlers.avalancheReturnReady(context(1), repeatSession, firstRepeatRound)
handlers.avalancheReturnReady(context(2), repeatSession, firstRepeatRound)
mockTime = mockTime + 5
runTask("avalanche-results-" .. repeatSession .. "-" .. firstRepeatRound)
check("all return acknowledgements move the session back to lobby", state().phase == "LOBBY")
confirmCleanup(1)
confirmCleanup(2)
settleProps()
local repeatCountdown, secondRepeatRound = beginRound(1, repeatSession)
finishCountdown(repeatCountdown)
check("same-lobby restart advances to a new round", state().phase == "ACTIVE"
    and secondRepeatRound == firstRepeatRound + 1)
handlers.avalancheFinish(context(1), repeatSession, secondRepeatRound, 900)
handlers.avalancheReturnReady(context(1), repeatSession, secondRepeatRound)
handlers.avalancheReturnReady(context(2), repeatSession, secondRepeatRound)
mockTime = mockTime + 5
runTask("avalanche-results-" .. repeatSession .. "-" .. secondRepeatRound)
check("second round completes using only its own acknowledgements", state().phase == "LOBBY")
handlers.avalancheLeave(context(1), repeatSession)
handlers.avalancheLeave(context(2), repeatSession)
confirmCleanup(1)
confirmCleanup(2)

settleProps()
handlers.avalancheCreate(context(3), "Straight Up")
local disconnectSession = state().sessionId
handlers.avalancheJoin(context(4), disconnectSession)
local disconnectRound = startRound(3, disconnectSession)
check("disconnect scenario reaches active round", state().phase == "ACTIVE")
grid.onPlayerDisconnect(3)
local afterDisconnect = state()
check("host disconnect during active round returns to lobby", afterDisconnect.phase == "LOBBY")
check("disconnect promotes remaining participant", afterDisconnect.hostID == 4)
check("disconnect resets props and racer state", afterDisconnect.propOwnerID == false
    and not afterDisconnect.propsReady and playerStatus(afterDisconnect, 4) == "WAITING")

handlers.avalancheJoin(context(1), disconnectSession)
handlers.avalancheJoin(context(2), disconnectSession)
for _, id in ipairs({ 1, 2, 4 }) do
    confirmCleanup(id)
end
settleProps()
handlers.avalancheStart(context(4), disconnectSession)
local placementRound = state().round
check("slot follows the initial sorted start grid", state().participants[2].startSlot == 2)
handlers.avalancheLeave(context(1), disconnectSession)
check("participant change invalidates pool and the preparation barrier",
    state().phase == "LOBBY" and state().startCount == nil
        and playerStatus(state(), 2) == "WAITING" and playerStatus(state(), 4) == "WAITING")
for _, id in ipairs({ 1, 2, 4 }) do confirmCleanup(id) end
settleProps()
local placementTask, activeRound = beginRound(4, disconnectSession, { 2, 4 })
finishCountdown(placementTask)
check("replanned owners start only after all remaining participants are ready",
    state().phase == "ACTIVE" and playerStatus(state(), 2) == "RACING"
        and playerStatus(state(), 4) == "RACING")
handlers.avalancheFinish(context(2), disconnectSession, activeRound, 200)
check("first finisher moves session to results", state().phase == "RESULTS")

handlers.avalancheFinish(context(4), disconnectSession, activeRound, 250)
handlers.avalancheReturnReady(context(2), disconnectSession, activeRound)
handlers.avalancheReturnReady(context(4), disconnectSession, activeRound)
mockTime = mockTime + 5
runTask("avalanche-results-" .. disconnectSession .. "-" .. activeRound)
for _, id in ipairs({ 2, 4 }) do
    confirmCleanup(id)
end
settleProps()
local lastTask, lastRound = beginRound(4, disconnectSession, { 2, 4 })
finishCountdown(lastTask)
local ownerDisconnectEpoch = state(2).epoch
grid.onPlayerDisconnect(2)
local ownerDisconnectState = state(4)
check("non-host pool-owner disconnect cancels the incomplete active round",
    ownerDisconnectState.phase == "LOBBY" and ownerDisconnectState.hostID == 4
        and playerStatus(ownerDisconnectState, 4) == "WAITING" and #ownerDisconnectState.poolPlan == 0)
check("owner disconnect advances epoch and requires cleanup from the connected owner",
    ownerDisconnectState.epoch > ownerDisconnectEpoch and ownerDisconnectState.awaitingCleanup)
startReady(4, disconnectSession, lastRound)
check("a stale startReady from the retired owner plan cannot advance the new epoch",
    state(4).phase == "LOBBY" and playerStatus(state(4), 4) == "WAITING")
confirmCleanup(4)
settleProps()
local replacementTask = beginRound(4, disconnectSession)
finishCountdown(replacementTask)
check("remaining participant can rebuild and start a complete pool after cleanup",
    state(4).phase == "ACTIVE" and state(4).epoch > ownerDisconnectEpoch
        and #state(4).poolPlan == state(4).poolSize)

service.onMapChanged()
check("map change clears session", state().active == false and state().phase == "INACTIVE")
checkSnapshotFoundation(state())

handlers.avalancheCreate(context(1), "Bumps")
local firstSession = state(1).sessionId
handlers.avalancheJoin(context(2), firstSession)
handlers.avalancheCreate(context(3), "Straight Up")
local secondSession = state(3).sessionId
local advertised = lastMessage("avalancheLobbies", "all").lobbies
check("two joinable lobbies have independent ids and offsets", #advertised == 2
    and state(1).offsetX == 0 and state(3).offsetX == 2600 and firstSession ~= secondSession)
check("both slots are reserved against overlapping Football bounds",
    grid.conflictsWithArenaBounds({ minX = 0, maxX = 2, minY = 10, maxY = 20, minZ = 250, maxZ = 260 })
    and grid.conflictsWithArenaBounds({ minX = 2600, maxX = 2602, minY = 10, maxY = 20, minZ = 250, maxZ = 260 }))
check("a Football arena beneath the reserved volumes stays eligible",
    not grid.conflictsWithArenaBounds({ minX = 0, maxX = 2, minY = 10, maxY = 20, minZ = 0, maxZ = 10 }))
handlers.avalancheCreate(context(4), "Bumps")
check("third session cannot race in either reserved slot", state(4).errorCode == "no_spatial_slot")
handlers.avalancheJoin(context(4), secondSession)
handlers.avalancheJoin(context(1), secondSession)
check("players remain in their single existing session", state(1).sessionId == firstSession
    and state(1).errorCode == "lobby_exists")
local aTask, aRound = beginRound(1, firstSession, { 1, 2 })
local bTask, bRound = beginRound(3, secondSession, { 3, 4 })
finishCountdown(aTask)
check("first timer activates only its own session", state(1).phase == "ACTIVE" and state(3).phase == "COUNTDOWN")
finishCountdown(bTask)
local secondActive = state(3)
propsReady(1, secondSession, bRound, false)
handlers.avalancheFinish(context(1), secondSession, bRound, 300)
handlers.avalancheLeave(context(1), secondSession)
check("cross-session mutations are rejected", state(3) == secondActive
    and grid.findSessionByParticipant(1).id == firstSession)
handlers.avalancheFinish(context(2), firstSession, aRound, 1200)
check("first winner does not finish the second race", state(1).phase == "RESULTS"
    and state(1).winner.playerID == 2 and state(3).phase == "ACTIVE")
grid.onPlayerDisconnect(2)
handlers.avalancheLeave(context(1), firstSession)
check("first cleanup leaves the second race and props owner intact", not state(1).active
    and state(3) == secondActive and grid.findSessionByParticipant(3).propOwnerID == 3)
handlers.avalancheCreate(context(1), "Straight Up")
check("departed player cannot create another arena until their own cleanup", state(1).errorCode == "prop_cleanup_pending")
grid.onPlayerDisconnect(1)
handlers.avalancheCreate(context(1), "Straight Up")
check("clearing disconnected cleanup still leaves the timed drain on the only free arena",
    state(1).errorCode == "no_spatial_slot" and state(3) == secondActive)
settleProps()
handlers.avalancheCreate(context(1), "Straight Up")
check("released horizontal slot is reusable", state(1).offsetX == 0 and state(1).sessionId ~= firstSession)
finishCountdown(aTask)
check("old timers cannot mutate the new occupant of a released slot", state(1).phase == "LOBBY")
local previewSession = state(1).sessionId
handlers.avalancheJoin(context(2), previewSession)
local firstPreviewMembership = membershipGeneration(2)
handlers.avalancheLeave(context(2), previewSession)
local previewTicket = confirmCleanup(2)
handlers.avalancheJoin(context(2), previewSession)
local secondPreviewMembership = membershipGeneration(2)
handlers._avalancheLeave(context(2), previewSession, firstPreviewMembership)
check("stale round-0 Leave cannot remove a same-lobby rejoin",
    secondPreviewMembership ~= firstPreviewMembership and membershipGeneration(2) == secondPreviewMembership)
handlers.avalancheLeave(context(2), previewSession)
local replacementTicket = state(2).cleanupTicket
handlers.avalancheCleanupReady(context(2), previewSession, 0, previewTicket)
check("old ACK cannot confirm a second departure in the same preview",
    state(2).awaitingCleanup and state(2).cleanupTicket == replacementTicket
        and previewTicket ~= replacementTicket)
handlers.avalancheLeave(context(1), previewSession)
local disconnectedTicket = state(1).cleanupTicket
grid.onPlayerDisconnect(1)
handlers.avalancheStateRequest(context(1))
local afterDisconnect = state(1)
handlers.avalancheCleanupReady(context(1), previewSession, 0, disconnectedTicket)
check("disconnected client's ACK cannot release the other client or recreate a receipt",
    state(1) == afterDisconnect and not state(1).awaitingCleanup
        and state(2).cleanupTicket == replacementTicket)
handlers.avalancheCreate(context(1), "Straight Up")
check("closed preview keeps its slot until the last client removes it", state(1).errorCode == "no_spatial_slot")
confirmCleanup(2)
handlers.avalancheCreate(context(1), "Straight Up")
check("closed preview releases its slot on final cleanup ACK", state(1).offsetX == 0)
service.onMapChanged()
check("map transition clears both membership indexes", not grid.findSessionByParticipant(1)
    and not grid.findSessionByParticipant(3) and #lastMessage("avalancheLobbies", "all").lobbies == 0)

handlers.avalancheCreate(context(1), "Bumps")
local diagnosticSession = state(1).sessionId
handlers.avalancheStart(context(1), diagnosticSession)
local diagnosticRound = state(1).round
propsReady(1, diagnosticSession, diagnosticRound, false, {
    code = "prop_surface_height_mismatch", context = { index = 3, expected = 248, actual = 244, delta = -4 },
})
check("diagnostic false ACK returns its session to LOBBY and requires cleanup",
    state(1).phase == "LOBBY" and state(1).awaitingCleanup)
local diagnosticLog = errorLogs[#errorLogs]
check("server log includes client reason and surface context",
    diagnosticLog and diagnosticLog:find("prop_surface_height_mismatch", 1, true)
        and diagnosticLog:find("index=3", 1, true) and diagnosticLog:find("actual=244", 1, true))
check("server traces the negative readiness ACK and the resulting reset",
    errorLogs[#errorLogs - 1] and errorLogs[#errorLogs - 1]:find("code=readiness_ack_received", 1, true)
        and errorLogs[#errorLogs - 1]:find("ready=false", 1, true)
        and errorLogs[#errorLogs]:find("code=round_reset", 1, true)
        and errorLogs[#errorLogs]:find("reason=client_rejected_pool", 1, true))
confirmCleanup(1)
settleProps()
handlers.avalancheStart(context(1), diagnosticSession)
local legacyRound = state(1).round
propsReady(1, diagnosticSession, legacyRound, false)
check("legacy false ACK without optional diagnostics remains compatible",
    state(1).phase == "LOBBY" and errorLogs[#errorLogs - 1]
        and errorLogs[#errorLogs - 1]:find("legacy_unspecified", 1, true))
confirmCleanup(1)
settleProps()
handlers.avalancheStart(context(1), diagnosticSession)
local pendingRound = state(1).round
propsReady(1, diagnosticSession, pendingRound, "pending", {
    state = "pending", code = "prop_sync_pending", context = {
        reason = "network_registration_pending", vid = 104, index = 1, generation = 1, waitMs = 1500,
    },
})
check("intermediate registration ACK does not activate or reset the countdown",
    state(1).phase == "PREPARING" and not state(1).propsReady)
local plannedForOwner = 0
for _, item in ipairs(state(1).poolPlan or {}) do
    if tonumber(item.ownerID) == 1 and item.status == "PLANNED" then plannedForOwner = plannedForOwner + 1 end
end
check("native rejection regression begins with two planned slots", plannedForOwner >= 2)
local nativeSpawnLogStart = #infoLogs
local firstRejectedPayload = nativeRockSpawn(1, 104, "rocks_5")
local diagnosticFilename = ("x"):rep(100)
firstRejectedPayload.vcf.partConfigFilename = diagnosticFilename
firstRejectedPayload.vcf.parts.additional = "unlogged_part"
spawnDataToParse = firstRejectedPayload
local firstRejected = services_vehicles.onVehicleSpawn(1, 104, "{}")
local secondRejectedPayload = {
    jbm = "rocks", configName = "rock8", configurationName = "rock9",
    vcf = { model = "rocks", mainPartName = "rocks", configName = "rock8",
        configurationName = "rock9", parts = {}, paints = {} },
    vid = 105, pid = 1,
}
spawnDataToParse = secondRejectedPayload
local secondRejected = services_vehicles.onVehicleSpawn(1, 105, "{}")
local nativeSpawnLogs = {}
for index = nativeSpawnLogStart + 1, #infoLogs do
    if infoLogs[index]:find("event=native_spawn", 1, true) then
        nativeSpawnLogs[#nativeSpawnLogs + 1] = infoLogs[index]
    end
end
local firstNativeLog, secondNativeLog = nativeSpawnLogs[1], nativeSpawnLogs[2]
check("two distinct cap-rejected native VIDs keep their own bounded payload diagnostics",
    firstRejected ~= nil and secondRejected ~= nil and #nativeSpawnLogs == 2
        and firstNativeLog and firstNativeLog:find("vid=104", 1, true)
        and firstNativeLog:find("configName=nil", 1, true)
        and firstNativeLog:find("vcfModel=rocks", 1, true)
        and firstNativeLog:find("partsRocks=rocks_5", 1, true)
        and firstNativeLog:find("partsCount=2", 1, true)
        and firstNativeLog:find("vcfPartConfigFilename=" .. diagnosticFilename:sub(1, 80) .. " ", 1, true)
        and firstNativeLog:find("slot=unknown", 1, true)
        and firstNativeLog:find("generation=unknown", 1, true)
        and firstNativeLog:find("vehicleCap=1", 1, true)
        and firstNativeLog:find("currentCount=1", 1, true)
        and firstNativeLog:find("effectiveMaxCars=20", 1, true)
        and firstNativeLog:find("outcome=group_or_native_registration_rejected", 1, true)
        and secondNativeLog and secondNativeLog:find("vid=105", 1, true)
        and secondNativeLog:find("configName=rock8", 1, true)
        and secondNativeLog:find("configurationName=rock9", 1, true)
        and secondNativeLog:find("vcfConfigurationName=rock9", 1, true)
        and secondNativeLog:find("partsCount=0", 1, true)
        and secondNativeLog:find("slot=unknown", 1, true)
        and secondNativeLog:find("generation=unknown", 1, true)
        and #firstNativeLog <= 1200 and #secondNativeLog <= 1200)
check("native rejection diagnostics do not leak other configs or planned slot identities",
    firstNativeLog and not firstNativeLog:find("rock2", 1, true)
        and not firstNativeLog:find("unlogged_part", 1, true)
        and not firstNativeLog:find("rock8", 1, true) and not firstNativeLog:find("rock9", 1, true)
        and not firstNativeLog:find("slot=1", 1, true) and not firstNativeLog:find("slot=2", 1, true)
        and secondNativeLog and not secondNativeLog:find("rock2", 1, true)
        and not secondNativeLog:find("rock5", 1, true)
        and not secondNativeLog:find("slot=1", 1, true) and not secondNativeLog:find("slot=2", 1, true))
local beforeSteelRejectLogs = #infoLogs
spawnDataToParse = { jbm = "steel_coil", configName = "2ton_alu", vid = 106, pid = 1,
    vcf = { model = "steel_coil", mainPartName = "steel_coil",
        parts = { steel_coil_type = "steel_coil_brass" }, paints = {} } }
local steelRejected = services_vehicles.onVehicleSpawn(1, 106, "{}")
local steelDiagnostic
for index = beforeSteelRejectLogs + 1, #infoLogs do
    if infoLogs[index]:find("event=native_spawn", 1, true) then steelDiagnostic = infoLogs[index] end
end
check("vehicleCap rejection of steel_coil logs its selected part",
    steelRejected ~= nil and steelDiagnostic
        and steelDiagnostic:find("partsSteelCoilType=steel_coil_brass", 1, true))
local beforeForeignRejectLogs = #infoLogs
spawnDataToParse = { jbm = "pickup", vid = 107, pid = 1,
    vcf = { model = "pickup", mainPartName = "pickup", parts = {}, paints = {} } }
check("foreign vehicleCap rejection does not log an Avalanche prop",
    services_vehicles.onVehicleSpawn(1, 107, "{}") ~= nil and #infoLogs == beforeForeignRejectLogs)
local timeoutTask = #scheduled
finishCountdown(timeoutTask)
check("pending registration times out distinctly with its last known cause",
    state(1).phase == "LOBBY" and errorLogs[#errorLogs - 1]
        and errorLogs[#errorLogs - 1]:find("prop_registration_timeout", 1, true)
        and errorLogs[#errorLogs - 1]:find("network_registration_pending", 1, true)
        and errorLogs[#errorLogs - 1]:find("vid=104", 1, true)
        and errorLogs[#errorLogs - 1]:find("index=1", 1, true)
        and errorLogs[#errorLogs - 1]:find("generation=1", 1, true)
        and errorLogs[#errorLogs - 1]:find("waitMs=1500", 1, true)
        and errorLogs[#errorLogs]:find("code=round_reset", 1, true))
confirmCleanup(1)
settleProps()
handlers.avalancheStart(context(1), diagnosticSession)
finishCountdown(#scheduled)
check("missing readiness ACK uses the separate generic timeout diagnostic",
    state(1).phase == "LOBBY" and errorLogs[#errorLogs - 1]
        and errorLogs[#errorLogs - 1]:find("prop_readiness_timeout", 1, true)
        and errorLogs[#errorLogs]:find("code=round_reset", 1, true))
check("preparation timeout remains visible in lobby snapshot", state(1).statusReason == "preparation_timeout")
confirmCleanup(1)
settleProps()
handlers.avalancheStart(context(1), diagnosticSession)
local resumedRound = state(1).round
propsReady(1, diagnosticSession, resumedRound, "pending", {
    state = "pending", code = "prop_sync_pending", context = { reason = "network_registration_pending" },
})
registerPlannedProps(state(1))
check("native register outcome is logged with its VID and slot",
    hasInfoLog("event=native_register") and hasInfoLog("outcome=accepted")
        and hasInfoLog("slot=1") and hasInfoLog("generation=1"))
startReady(1, diagnosticSession, resumedRound)
check("successful ready ACK supersedes the intermediate pending state",
    state(1).phase == "COUNTDOWN" and state(1).propsReady)

-- A deleted pool object vacates its fixed server slot. The replacement must be
-- registered under a new pool generation before a fresh owner ACK can resume COUNTDOWN.
local beforeDelete = state(1)
local replacementSlot = beforeDelete.poolPlan[1]
local oldVID, ownerID = tonumber(replacementSlot.networkVID), tonumber(replacementSlot.ownerID)
local oldPoolGeneration, oldSlotGeneration, oldCountdownTask = beforeDelete.poolGeneration,
    beforeDelete.poolPlan[1].generation, #scheduled
local deleteObservedRegistryCleared = false
local deleteDelegate = service.onNativeVehicleDeleted
service.onNativeVehicleDeleted = function(playerID, vehID, registered)
    deleteObservedRegistryCleared = players[playerID].vehicles[tonumber(vehID)] == nil
        and registered ~= nil and tonumber(registered.vehicleID) == tonumber(vehID)
    return deleteDelegate(playerID, vehID, registered)
end
services_vehicles.onVehicleDeleted(ownerID, oldVID)
check("native delete outcome is logged with its VID and slot",
    hasInfoLog("event=native_delete") and hasInfoLog("vid=" .. tostring(oldVID))
        and hasInfoLog("slot=1") and hasInfoLog("outcome=deleted"))
local vacant = state(1)
local replacementTimeoutTask = #scheduled
check("native deletion vacates the same desired slot and advances generation",
    vacant.poolPlan[1].networkVID == nil and vacant.poolPlan[1].status == "PLANNED"
        and vacant.poolPlan[1].generation > oldSlotGeneration
        and vacant.poolGeneration > oldPoolGeneration and vacant.phase == "COUNTDOWN")
check("vacancy is published only after exact server registry removal",
    deleteObservedRegistryCleared and players[ownerID].vehicles[oldVID] == nil)
local vacancyGeneration = vacant.poolGeneration
deleteDelegate(ownerID, oldVID, { vehicleID = oldVID, pid = ownerID,
    serverVehicleID = tostring(ownerID) .. "-" .. tostring(oldVID), jbeam = "rocks" })
check("duplicate stale deletion cannot advance or rebind a vacant slot",
    state(1).poolGeneration == vacancyGeneration and state(1).poolPlan[1].networkVID == nil)

local replacementVID = nextTestVID + 100
local replacementData = nativePlannedSpawn(replacementSlot, replacementVID)
spawnDataToParse = replacementData
local wrongOwnerVID = replacementVID + 1
replacementData.vid, replacementData.pid = wrongOwnerVID, 2
local wrongOwnerRejected = services_vehicles.onVehicleSpawn(2, wrongOwnerVID, "{}")
replacementData.vid, replacementData.pid = replacementVID, ownerID
check("wrong owner cannot claim the vacant desired slot",
    wrongOwnerRejected ~= nil and vacant.poolPlan[1].networkVID == nil
        and players[2].vehicles[wrongOwnerVID] == nil)

local wrongModelVID = replacementVID + 2
replacementData.jbm, replacementData.vcf.model, replacementData.vcf.mainPartName = "wrong_model", "wrong_model", "wrong_model"
replacementData.vid = wrongModelVID
spawnDataToParse = replacementData
local wrongModelRejected = services_vehicles.onVehicleSpawn(ownerID, wrongModelVID, "{}")
replacementData.jbm, replacementData.vcf.model, replacementData.vcf.mainPartName =
    replacementSlot.model, replacementSlot.model, replacementSlot.model
replacementData.vid = replacementVID
check("wrong model cannot claim the vacant desired slot",
    wrongModelRejected ~= nil and state(1).poolPlan[1].networkVID == nil
        and players[ownerID].vehicles[wrongModelVID] == nil)

spawnDataToParse = replacementData
local replacementRejected = services_vehicles.onVehicleSpawn(ownerID, replacementVID, "{}")
local rebound = state(1)
check("valid replacement VID rebinds the same owner and slot",
    replacementRejected == nil and tonumber(rebound.poolPlan[1].networkVID) == replacementVID
        and rebound.poolPlan[1].status == "REGISTERED"
        and tonumber(rebound.poolPlan[1].ownerID) == ownerID
        and rebound.poolGeneration > vacant.poolGeneration)
local oldVIDStillPlanned = false
for _, item in ipairs(rebound.poolPlan) do
    if tonumber(item.networkVID) == oldVID then oldVIDStillPlanned = true end
end
check("old VID is absent from every rebound desired slot", not oldVIDStillPlanned)
handlers.avalanchePropsReady(context(ownerID), diagnosticSession, resumedRound, true, nil,
    rebound.epoch, oldPoolGeneration)
check("stale old-generation readiness ACK cannot ready the replacement",
    state(1).propReadyOwners[ownerID] ~= true)
propsReady(ownerID, diagnosticSession, resumedRound, true)
local resumedCountdown = state(1)
check("fresh replacement ACK schedules a new COUNTDOWN deadline",
    resumedCountdown.phase == "COUNTDOWN" and resumedCountdown.countdownEndsAt ~= nil
        and #scheduled > oldCountdownTask)
finishCountdown(replacementTimeoutTask)
check("stale bounded replacement timeout cannot drain a ready pool", state(1).phase == "COUNTDOWN")
finishCountdown(oldCountdownTask)
check("stale countdown task cannot activate the rebound pool", state(1).phase == "COUNTDOWN")
finishCountdown(#scheduled)
check("rebound pool activates only after the replacement countdown", state(1).phase == "ACTIVE")

local secondSlot = state(1).poolPlan[2]
local secondOldVID = tonumber(secondSlot.networkVID)
services_vehicles.onVehicleDeleted(ownerID, secondOldVID)
check("ACTIVE native deletion remains fail-closed", state(1).phase == "LOBBY"
    and #state(1).poolPlan == 0 and errorLogs[#errorLogs]
        and errorLogs[#errorLogs]:find("active_pool_prop_deleted", 1, true))
handlers.avalancheCreate(context(4), "Bumps")
local failedSession = state(4).sessionId
handlers.avalancheStart(context(4), failedSession)
local failedRound = state(4)
registerPlannedProps(failedRound)
failedRound = state(4)
local failedSlot = failedRound.poolPlan[1]
local failedOwner = tonumber(failedSlot.ownerID)
local failedOldVID = tonumber(failedSlot.networkVID)
services_vehicles.onVehicleDeleted(failedOwner, failedOldVID)
failedRound = state(4)
local failedVID = replacementVID + 3
replacementData.vid, replacementData.pid = failedVID, failedOwner
spawnDataToParse = replacementData
check("replacement registration attempt enters the reserved slot",
    services_vehicles.isModeOwnedSpawn(players[failedOwner], failedSlot.model, replacementData, failedVID)
        and tonumber(state(4).poolPlan[1].networkVID) == failedVID)
service.onNativeVehicleRegistrationFailed(failedOwner, failedVID)
check("failed replacement registration resets and drains the pool",
    state(4).phase == "LOBBY" and #state(4).poolPlan == 0)
confirmCleanup(4)
settleProps()
handlers.avalancheJoin(context(3), failedSession)
confirmCleanup(3)
handlers.avalancheSetPool(context(4), failedSession, { difficulty = "hard", poolSize = 6, releaseInterval = 1 })
handlers.avalancheStart(context(4), failedSession)
local multiOwnerState = state(4)
local nonHostOwner
for _, item in ipairs(multiOwnerState.poolPlan or {}) do
    if tonumber(item.ownerID) ~= 4 then nonHostOwner = tonumber(item.ownerID); break end
end
check("multi-owner pool assigns slots to a non-host owner", nonHostOwner == 3)
local nonHostLogStart = #infoLogs
spawnDataToParse = {
    jbm = "rocks", configName = "rock2",
    vcf = { model = "rocks", mainPartName = "rocks", configName = "rock2", parts = {}, paints = {} },
    vid = replacementVID + 4, pid = 3,
}
local nonHostRejected = services_vehicles.onVehicleSpawn(3, replacementVID + 4, "{}")
local nonHostSpawnLog
for index = nonHostLogStart + 1, #infoLogs do
    if infoLogs[index]:find("event=native_spawn", 1, true) then nonHostSpawnLog = infoLogs[index] end
end
check("non-host pool owner spawn rejection is logged via poolAssignments",
    nonHostRejected ~= nil and nonHostSpawnLog ~= nil
        and nonHostSpawnLog:find("owner=3", 1, true) ~= nil
        and nonHostSpawnLog:find("vid=" .. tostring(replacementVID + 4), 1, true) ~= nil)

-- Issue #51: poolAvailability matrix (1-5 participants x track x difficulty x MaxCars),
-- lobby metadata, recalculation on track/pool/join/leave/disconnect, and start re-check.
for _, id in ipairs({ 1, 2, 3, 4 }) do
    local s = state(id)
    if s and s.sessionId then
        handlers.avalancheLeave(context(id), s.sessionId, membershipGeneration(id))
        confirmCleanup(id)
    end
end
settleProps()

local player5 = {
    playerID = 5,
    playerName = "Player 5",
    group = "default",
    vehicles = setmetatable({ [105] = { vehicleID = 105, jbeam = "pickup" } }, vehicleMapMeta),
}
players[#players + 1] = player5
services_players.players[player5.playerName] = player5

local savedMaxCars = services_core.data.MaxCars
local expectedPropCounts = {
    Bumps = { easy = 2, medium = 3, hard = 3 },
    ["Straight Up"] = { easy = 2, medium = 3, hard = 4 },
}
local difficulties = services_avalancheCatalog.difficulties

local function findLobby(sessionId)
    local payload = lastMessage("avalancheLobbies", communications_tx.ALL_PLAYERS)
        or lastMessage("avalancheLobbies")
    for _, lobby in ipairs(payload and payload.lobbies or {}) do
        if lobby.sessionId == sessionId then return lobby end
    end
end

local function assertPoolAvailability(snap, label, trackId, count, maxCars, expectedDiff, expectedSize)
    local pa = snap.poolAvailability
    local expectedFree = maxCars and (count * math.max(0, math.floor(maxCars - 1))) or nil
    local expectedReason = maxCars == nil and "native_capacity_unavailable" or "native_vehicle_capacity"
    local expectedCurrentOk = expectedFree ~= nil and expectedFree >= expectedSize
    check(label .. " has poolAvailability without silent shrink",
        type(pa) == "table" and snap.difficulty == expectedDiff and snap.poolSize == expectedSize)
    check(label .. " freeCapacity matches", pa.freeCapacity == expectedFree)
    local expectedCurrentReason = nil
    if not expectedCurrentOk then expectedCurrentReason = expectedReason end
    check(label .. " currentPoolAvailable matches",
        pa.currentPoolAvailable == expectedCurrentOk
            and pa.currentPoolReason == expectedCurrentReason)
    for _, diff in ipairs({ "easy", "medium", "hard" }) do
        local preset = difficulties[diff]
        local entry = pa.byDifficulty and pa.byDifficulty[diff]
        local ok = expectedFree ~= nil and expectedFree >= preset.poolSize
        local expectedDiffReason = nil
        if not ok then expectedDiffReason = expectedReason end
        check(label .. " byDifficulty." .. diff,
            type(entry) == "table"
                and entry.available == ok
                and entry.reason == expectedDiffReason
                and entry.poolSize == preset.poolSize
                and entry.propCount == expectedPropCounts[trackId][diff])
    end
end

services_core.data.MaxCars = 20
handlers.avalancheCreate(context(1), "Bumps")
local matrixSession = state(1).sessionId
check("new lobby publishes difficulty, poolSize, releaseInterval",
    (function()
        local lobby = findLobby(matrixSession)
        return lobby ~= nil and lobby.difficulty == "medium"
            and lobby.poolSize == 4 and lobby.releaseInterval == 3
    end)())

for count = 1, 5 do
    if count > 1 then
        handlers.avalancheJoin(context(count), matrixSession)
        check("join " .. count .. " updates participant count",
            #state(1).participants == count)
    end
    for _, trackId in ipairs({ "Bumps", "Straight Up" }) do
        for _, maxCars in ipairs({ 20, 3 }) do
            services_core.data.MaxCars = maxCars
            handlers.avalancheSetTrack(context(1), matrixSession, trackId)
            for _, diff in ipairs({ "easy", "medium", "hard" }) do
                local preset = difficulties[diff]
                handlers.avalancheSetPool(context(1), matrixSession, { difficulty = diff })
                local snap = state(1)
                local label = string.format("matrix n=%d track=%s maxCars=%d diff=%s",
                    count, trackId, maxCars, diff)
                assertPoolAvailability(snap, label, trackId, count, maxCars, diff, preset.poolSize)
                local lobby = findLobby(matrixSession)
                check(label .. " lobby reflects pool metadata",
                    lobby ~= nil and lobby.trackId == trackId
                        and lobby.difficulty == diff
                        and lobby.poolSize == preset.poolSize
                        and lobby.releaseInterval == preset.intervalSeconds)
            end
        end
    end
end

-- Custom poolSize distinct from preset.poolSize checks currentPoolAvailable vs byDifficulty.
services_core.data.MaxCars = 3
handlers.avalancheSetTrack(context(1), matrixSession, "Bumps")
handlers.avalancheSetPool(context(1), matrixSession, { difficulty = "easy", poolSize = 11, releaseInterval = 5 })
do
    local snap = state(1)
    local pa = snap.poolAvailability
    check("custom poolSize=11 with 5 participants (free=10) rejects current pool without shrinking",
        snap.difficulty == "easy" and snap.poolSize == 11
            and pa.freeCapacity == 10
            and pa.currentPoolAvailable == false
            and pa.currentPoolReason == "native_vehicle_capacity"
            and pa.byDifficulty.easy.available == true
            and pa.byDifficulty.medium.available == true
            and pa.byDifficulty.hard.available == false)
end

-- Leave / join / disconnect recalculate poolAvailability immediately.
handlers.avalancheSetPool(context(1), matrixSession, { difficulty = "easy" })
for _, id in ipairs({ 5, 4, 3 }) do
    handlers.avalancheLeave(context(id), matrixSession, membershipGeneration(id))
    confirmCleanup(id)
end
do
    local snap = state(1)
    assertPoolAvailability(snap, "after leaves n=2 maxCars=3", "Bumps", 2, 3, "easy", 4)
end
handlers.avalancheLeave(context(2), matrixSession, membershipGeneration(2))
confirmCleanup(2)
do
    local snap = state(1)
    assertPoolAvailability(snap, "after leave n=1 maxCars=3", "Bumps", 1, 3, "easy", 4)
end
handlers.avalancheJoin(context(3), matrixSession)
do
    local snap = state(1)
    assertPoolAvailability(snap, "after rejoin n=2 maxCars=3", "Bumps", 2, 3, "easy", 4)
end
grid.onPlayerDisconnect(3)
do
    local snap = state(1)
    assertPoolAvailability(snap, "after disconnect n=1 maxCars=3", "Bumps", 1, 3, "easy", 4)
end

-- Re-check before avalancheStart when MaxCars drops after lobby setup.
services_core.data.MaxCars = 20
handlers.avalancheSetPool(context(1), matrixSession, { difficulty = "hard" })
check("hard preset is initially available at MaxCars=20",
    state(1).poolAvailability.currentPoolAvailable == true)
services_core.data.MaxCars = 3
handlers.avalancheStart(context(1), matrixSession)
do
    local snap = state(1)
    check("avalancheStart rejects when MaxCars dropped without shrinking poolSize",
        snap.phase == "LOBBY" and snap.errorCode == "native_vehicle_capacity"
            and snap.poolSize == 12 and snap.difficulty == "hard"
            and snap.poolAvailability.freeCapacity == 2
            and snap.poolAvailability.currentPoolAvailable == false
            and snap.poolAvailability.currentPoolReason == "native_vehicle_capacity")
end

-- Missing MaxCars reports native_capacity_unavailable.
services_core.data.MaxCars = nil
handlers.avalancheStart(context(1), matrixSession)
do
    local snap = state(1)
    check("avalancheStart rejects when MaxCars is unavailable",
        snap.phase == "LOBBY" and snap.errorCode == "native_capacity_unavailable"
            and snap.poolSize == 12 and snap.poolAvailability.freeCapacity == nil
            and snap.poolAvailability.currentPoolAvailable == false
            and snap.poolAvailability.currentPoolReason == "native_capacity_unavailable")
end
services_core.data.MaxCars = savedMaxCars

-- Issue #133: create-lobby options are validated on the server and never silently shrunk.
do
    local function idle(id)
        handlers.avalancheStateRequest(context(id))
        return state(id)
    end
    local function rejects(label, trackId, opts, code)
        handlers.avalancheCreate(context(2), trackId, opts)
        local snap = state(2)
        check(label, snap.sessionId == nil and snap.active == false and snap.errorCode == code)
    end
    services_core.data.MaxCars = 20
    local snap = idle(2)
    check("idle snapshot exposes catalog presets and bounds",
        snap.difficulties.easy and snap.difficulties.medium and snap.difficulties.hard
            and snap.difficulties.extreme == nil and snap.poolSizeMin == 1 and snap.poolSizeMax == 12
            and snap.intervalMin == 1 and snap.intervalMax == 30
            and snap.roundDurationMin == 30 and snap.roundDurationMax == 900
            and snap.propGhostMin == 0 and snap.propGhostMax == 10)
    check("idle snapshot exposes the future host's free native capacity",
        snap.createAvailability and snap.createAvailability.freeCapacity == 19
            and snap.createAvailability.reason == nil)
    services_core.data.MaxCars = nil
    check("idle capacity reports unavailable MaxCars",
        idle(2).createAvailability.reason == "native_capacity_unavailable")
    services_core.data.MaxCars = 20

    rejects("create rejects unknown difficulty", "Bumps", { difficulty = "extreme" }, "invalid_pool_settings")
    rejects("create rejects non-string difficulty", "Bumps", { difficulty = 5 }, "invalid_pool_settings")
    rejects("create rejects poolSize above catalog max", "Bumps",
        { difficulty = "hard", poolSize = 13 }, "invalid_pool_settings")
    rejects("create rejects poolSize below catalog min", "Bumps",
        { difficulty = "easy", poolSize = 0 }, "invalid_pool_settings")
    rejects("create rejects fractional poolSize", "Bumps",
        { difficulty = "easy", poolSize = 2.5 }, "invalid_pool_settings")
    rejects("create rejects interval above catalog max", "Bumps",
        { difficulty = "medium", releaseInterval = 31 }, "invalid_pool_settings")
    rejects("create rejects interval outside the preset range", "Bumps",
        { difficulty = "hard", releaseInterval = 5 }, "invalid_pool_settings")
    rejects("create rejects non-table options", "Bumps", "hard", "invalid_pool_settings")
    rejects("create rejects short round", "Bumps", { roundDurationSec = 29 }, "invalid_pool_settings")
    rejects("create rejects long round", "Bumps", { roundDurationSec = 901 }, "invalid_pool_settings")
    rejects("create rejects fractional round", "Bumps", { roundDurationSec = 30.5 }, "invalid_pool_settings")
    rejects("create rejects long ghost protection", "Bumps", { propGhostSec = 11 }, "invalid_pool_settings")
    rejects("create rejects fractional ghost step", "Bumps", { propGhostSec = 1.25 }, "invalid_pool_settings")
    for _, value in ipairs({ -1, 0 / 0, math.huge }) do
        rejects("create rejects invalid duration " .. tostring(value), "Bumps",
            { roundDurationSec = value }, "invalid_pool_settings")
        rejects("create rejects invalid ghost " .. tostring(value), "Bumps",
            { propGhostSec = value }, "invalid_pool_settings")
    end
    rejects("create keeps rejecting an invalid track with options", "Nowhere",
        { difficulty = "easy" }, "invalid_track_id")
    services_core.data.MaxCars = 3
    rejects("create rejects poolSize above the host's free native capacity", "Bumps",
        { difficulty = "easy", poolSize = 3 }, "native_vehicle_capacity")
    services_core.data.MaxCars = nil
    rejects("create rejects options when MaxCars is unavailable", "Bumps",
        { difficulty = "easy" }, "native_capacity_unavailable")
    services_core.data.MaxCars = 20

    handlers.avalancheCreate(context(2), "Bumps", { difficulty = "hard", poolSize = 7,
        releaseInterval = 1.5, roundDurationSec = 60, propGhostSec = 0 })
    local lobby = state(2)
    check("create with options applies difficulty, poolSize and interval",
        lobby.phase == "LOBBY" and lobby.difficulty == "hard" and lobby.poolSize == 7
            and lobby.releaseInterval == 1.5 and lobby.roundDurationSec == 60
            and lobby.propGhostSec == 0 and lobby.poolAvailability.currentPoolAvailable == true)
    handlers.avalancheSetPool(context(2), lobby.sessionId, { difficulty = "hard", poolSize = 7,
        releaseInterval = 1.5, roundDurationSec = 29 })
    check("lobby rejects invalid duration", state(2).errorCode == "invalid_pool_settings"
        and state(2).roundDurationSec == 60)
    handlers.avalancheSetPool(context(2), lobby.sessionId, { difficulty = "hard", poolSize = 7,
        releaseInterval = 1.5, propGhostSec = 1.25 })
    check("lobby rejects invalid ghost step", state(2).errorCode == "invalid_pool_settings"
        and state(2).propGhostSec == 0)
    for _, value in ipairs({ -1, 0 / 0, math.huge }) do
        handlers.avalancheSetPool(context(2), lobby.sessionId, { difficulty = "hard", poolSize = 7,
            releaseInterval = 1.5, roundDurationSec = value })
        check("lobby rejects invalid duration " .. tostring(value),
            state(2).errorCode == "invalid_pool_settings" and state(2).roundDurationSec == 60)
        handlers.avalancheSetPool(context(2), lobby.sessionId, { difficulty = "hard", poolSize = 7,
            releaseInterval = 1.5, propGhostSec = value })
        check("lobby rejects invalid ghost " .. tostring(value),
            state(2).errorCode == "invalid_pool_settings" and state(2).propGhostSec == 0)
    end
    handlers.avalancheSetPool(context(2), lobby.sessionId, { difficulty = "hard", poolSize = 7,
        releaseInterval = 1.5 })
    check("legacy lobby update preserves duration and ghost settings",
        state(2).roundDurationSec == 60 and state(2).propGhostSec == 0)
    handlers.avalancheStart(context(2), lobby.sessionId)
    local preparing = state(2)
    check("created pool settings drive the server plan",
        preparing.phase == "PREPARING" and #preparing.poolPlan == 7 and preparing.releaseInterval == 1.5)
    handlers.avalancheLeave(context(2), lobby.sessionId, membershipGeneration(2))
    if state(2).cleanupTicket then confirmCleanup(2) end
    settleProps()
    mockTime = mockTime + 10

    handlers.avalancheCreate(context(2), "Straight Up", {})
    check("empty options use the medium preset defaults",
        state(2).difficulty == "medium" and state(2).poolSize == 8 and state(2).releaseInterval == 3
            and state(2).roundDurationSec == 180 and state(2).propGhostSec == 3)
    handlers.avalancheLeave(context(2), state(2).sessionId, membershipGeneration(2))
    if state(2).cleanupTicket then confirmCleanup(2) end
    settleProps()
    mockTime = mockTime + 10

    handlers.avalancheCreate(context(2), "Bumps")
    check("create without options keeps the legacy defaults",
        state(2).phase == "LOBBY" and state(2).difficulty == "medium"
            and state(2).poolSize == 4 and state(2).releaseInterval == 3
            and state(2).roundDurationSec == 180 and state(2).propGhostSec == 3)
    handlers.avalancheLeave(context(2), state(2).sessionId, membershipGeneration(2))
    if state(2).cleanupTicket then confirmCleanup(2) end
    settleProps()
    mockTime = mockTime + 10
    services_core.data.MaxCars = savedMaxCars
end

-- Issue #53: bounded progress validation, deterministic rank/ties, return counts, first-finish rule.
do
    local function findParticipant(snap, id)
        for _, p in ipairs(snap and snap.participants or {}) do
            if p.playerID == id then return p end
        end
    end

    handlers.avalancheLeave(context(1), matrixSession, membershipGeneration(1))
    if state(1).cleanupTicket then confirmCleanup(1) end
    settleProps()
    mockTime = mockTime + 10
    handlers.avalancheCreate(context(1), "Bumps")
    local hudSession = state(1).sessionId
    check("hud progress test session created", type(hudSession) == "string")

    -- Reject progress outside ACTIVE phase (LOBBY).
    check("progress rejected in LOBBY",
        handlers.avalancheProgress(context(1), hudSession, 0, 0.2, 400) == false)

    -- Solo start to test missing data vs single ranked participant.
    local soloTask = beginRound(1, hudSession, { 1 })
    local prepSnap = state(1)
    check("progress rejected in PREPARING/COUNTDOWN",
        handlers.avalancheProgress(context(1), hudSession, prepSnap.round, 0.1, 450) == false)
    finishCountdown(soloTask)
    local activeSnap = state(1)
    check("solo ACTIVE starts with nil rank and rankedCount=0",
        activeSnap.phase == "ACTIVE" and activeSnap.rankedCount == 0
            and findParticipant(activeSnap, 1).rank == nil)

    local savedMillis = GetCurrentTimeMillis
    local mockMs = 10000
    GetCurrentTimeMillis = function() return mockMs end

    -- Validation edge cases.
    check("progress rejected for wrong sessionId",
        handlers.avalancheProgress(context(1), "other-session", activeSnap.round, 0.3, 300) == false)
    check("progress rejected for stale round",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round + 1, 0.3, 300) == false)
    check("progress rejected for non-participant",
        handlers.avalancheProgress(context(2), hudSession, activeSnap.round, 0.3, 300) == false)
    check("progress rejected for NaN progress",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0 / 0, 300) == false)
    check("progress rejected for +inf progress",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, math.huge, 300) == false)
    check("progress rejected for negative progress",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, -0.01, 300) == false)
    check("progress rejected for progress > 1",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 1.01, 0) == false)
    check("progress rejected for negative distance",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.2, -1) == false)
    check("progress rejected for inf distance",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.2, math.huge) == false)
    check("progress rejected for absurd distance",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.2, 200000) == false)

    -- Valid solo progress + sub-second rate limit (220 ms) + per-second cap (4/s).
    check("solo valid progress accepted",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.25, 375) == true)
    do
        local snap = state(1)
        local me = findParticipant(snap, 1)
        check("solo rank is 1 without tie",
            snap.rankedCount == 1 and me.rank == 1 and me.tied == false
                and me.progress == 0.25 and me.distanceToFinish == 375)
    end
    mockMs = mockMs + 100
    check("progress rate-limited inside 220 ms",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.3, 350) == false)
    mockMs = mockMs + 150
    check("progress accepted at 250 ms",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.3, 350) == true)
    mockMs = mockMs + 250
    check("progress 3rd in same second accepted",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.35, 325) == true)
    mockMs = mockMs + 250
    check("progress 4th in same second accepted",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.4, 300) == true)
    mockMs = mockMs + 250
    check("progress 5th in same integer second rejected",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.45, 275) == false)
    mockTime = mockTime + 1
    mockMs = mockMs + 250
    check("progress accepted in next second",
        handlers.avalancheProgress(context(1), hudSession, activeSnap.round, 0.45, 275) == true)

    -- Finish solo round, return, confirm cleanup, test 3-player ranks/ties & first-finish rule.
    handlers.avalancheFinish(context(1), hudSession, activeSnap.round, 15000)
    do
        local res = state(1)
        check("RESULTS exposes returnReadyCount=0 and returnTotalCount=1",
            res.phase == "RESULTS" and res.returnReadyCount == 0 and res.returnTotalCount == 1)
    end
    handlers.avalancheReturnReady(context(1), hudSession, activeSnap.round)
    check("RESULTS returnReadyCount increments after player ACK",
        state(1).returnReadyCount == 1 and state(1).returnTotalCount == 1)
    mockTime = mockTime + 6
    runTask("avalanche-results-" .. hudSession .. "-" .. activeSnap.round)
    confirmCleanup(1)
    settleProps()

    handlers.avalancheJoin(context(2), hudSession)
    if state(2).cleanupTicket then confirmCleanup(2) end
    handlers.avalancheJoin(context(3), hudSession)
    if state(3).cleanupTicket then confirmCleanup(3) end
    local multiTask = beginRound(1, hudSession, { 1, 2, 3 })
    finishCountdown(multiTask)
    local multiRound = state(1).round
    mockTime = mockTime + 2
    mockMs = mockMs + 500
    check("multiplayer p1 progress 0.50",
        handlers.avalancheProgress(context(1), hudSession, multiRound, 0.50, 250) == true)
    check("multiplayer p2 progress 0.50 (tie)",
        handlers.avalancheProgress(context(2), hudSession, multiRound, 0.50, 250) == true)
    do
        local snap = state(1)
        local p1, p2, p3 = findParticipant(snap, 1), findParticipant(snap, 2), findParticipant(snap, 3)
        check("tie assigns rank=1 tied=true to p1/p2 and nil to unranked p3",
            snap.rankedCount == 2 and p1.rank == 1 and p1.tied == true
                and p2.rank == 1 and p2.tied == true and p3.rank == nil)
    end
    check("multiplayer p3 progress 0.20",
        handlers.avalancheProgress(context(3), hudSession, multiRound, 0.20, 400) == true)
    do
        local snap = state(1)
        local p1, p2, p3 = findParticipant(snap, 1), findParticipant(snap, 2), findParticipant(snap, 3)
        check("competition ranking assigns 1, 1, 3 on tie",
            snap.rankedCount == 3 and p1.rank == 1 and p1.tied == true
                and p2.rank == 1 and p2.tied == true and p3.rank == 3 and p3.tied == false)
    end
    mockTime = mockTime + 1
    mockMs = mockMs + 500
    check("multiplayer p2 overtakes to 0.80",
        handlers.avalancheProgress(context(2), hudSession, multiRound, 0.80, 100) == true)
    do
        local snap = state(1)
        local p1, p2, p3 = findParticipant(snap, 1), findParticipant(snap, 2), findParticipant(snap, 3)
        check("overtake updates ranks to 1, 2, 3 without tie",
            p2.rank == 1 and p2.tied == false and p1.rank == 2 and p1.tied == false
                and p3.rank == 3 and p3.tied == false)
    end
    -- First-finish rule preserved: p3 (rank 3, progress 0.20) crossing finish first still wins.
    handlers.avalancheFinish(context(3), hudSession, multiRound, 12345)
    do
        local res = state(1)
        check("first-finish rule preserved regardless of progress rank",
            res.phase == "RESULTS" and res.winner and res.winner.playerID == 3
                and res.winnerTimeMs == 12345 and res.returnTotalCount == 3)
    end
    -- Cleanup progress state on next round reset.
    mockTime = mockTime + 30
    runTask("avalanche-return-timeout-" .. hudSession .. "-" .. multiRound)
    GetCurrentTimeMillis = savedMillis
end

-- An ACTIVE round expires on the server, including when a finish packet arrives at the deadline.
do
    local records = 0
    services_avalancheLeaderboard = { recordFinishedRound = function() records = records + 1 end }
    for id = 1, 3 do
        if state(id).cleanupTicket then confirmCleanup(id) end
    end
    settleProps()
    mockTime = mockTime + 10
    handlers.avalancheCreate(context(1), "Bumps", { difficulty = "easy", poolSize = 4,
        releaseInterval = 5, roundDurationSec = 30, propGhostSec = 3 })
    local sessionId = state(1).sessionId
    local round = startRound(1, sessionId)
    local active = state(1)
    check("ACTIVE publishes round deadline", active.roundEndsAt == active.startedAt + 30
        and active.roundDurationSec == 30)
    mockTime = active.roundEndsAt
    handlers.avalancheFinish(context(1), sessionId, round, 1000)
    local results = state(1)
    check("finish at deadline becomes DNF without leaderboard record",
        results.phase == "RESULTS" and results.statusReason == "round_timeout"
        and results.participants[1].status == "DNF" and results.winner == nil and records == 0)
    runTask("avalanche-round-timeout-" .. sessionId .. "-" .. round .. "-" .. active.epoch)
    check("stale timeout does not change RESULTS", state(1).phase == "RESULTS" and records == 0)
    handlers.avalancheReturnReady(context(1), sessionId, round)
    mockTime = mockTime + 6
    runTask("avalanche-results-" .. sessionId .. "-" .. round)
    if state(1).cleanupTicket then confirmCleanup(1) end
    settleProps()
    mockTime = mockTime + 10
    local nextRound = startRound(1, sessionId)
    local nextActive = state(1)
    mockTime = nextActive.roundEndsAt
    runTask("avalanche-round-timeout-" .. sessionId .. "-" .. nextRound .. "-" .. nextActive.epoch)
    local timedOut = state(1)
    check("scheduled timeout ends unfinished round without leaderboard record",
        timedOut.phase == "RESULTS" and timedOut.statusReason == "round_timeout"
            and timedOut.participants[1].status == "DNF" and timedOut.winner == nil and records == 0)
    handlers.avalancheReturnReady(context(1), sessionId, nextRound)
    mockTime = mockTime + 6
    runTask("avalanche-results-" .. sessionId .. "-" .. nextRound)
    if state(1).cleanupTicket then confirmCleanup(1) end
    settleProps()
    mockTime = mockTime + 10
    local finalRound = startRound(1, sessionId)
    local finalActive = state(1)
    mockTime = finalActive.startedAt + 5
    handlers.avalancheFinish(context(1), sessionId, finalRound, 5000)
    check("finish before deadline records leaderboard result",
        state(1).phase == "RESULTS" and state(1).winner.playerID == 1
            and state(1).participants[1].status == "FINISHED" and records == 1)
end

-- Two-session slot limit matrix across every phase, drain/cleanup accounting, and single-slot release.
do
    grid.clearForMapChange()
    local function lastLobbies()
        return lastMessage("avalancheLobbies", communications_tx.ALL_PLAYERS) or lastMessage("avalancheLobbies")
    end
    local function assertLobbies(label, expectedOccupied, expectedDraining, expectedCanCreate)
        local p = lastLobbies()
        check(label, p and p.occupiedSlots == expectedOccupied and p.maxSlots == 2
            and p.drainingSlots == expectedDraining and p.canCreate == expectedCanCreate)
    end
    assertLobbies("clean map reports 0/2 slots free and canCreate=true", 0, 0, true)

    -- Create session 1 and session 2 in LOBBY; 3rd session is rejected.
    mockTime = mockTime + 10
    handlers.avalancheCreate(context(1), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    local s1 = state(1).sessionId
    assertLobbies("first LOBBY reserves 1/2 slots", 1, 0, true)
    handlers.avalancheCreate(context(2), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    local s2 = state(2).sessionId
    assertLobbies("second LOBBY reserves 2/2 slots and disables canCreate", 2, 0, false)
    handlers.avalancheCreate(context(3), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    check("third session rejected in LOBBY/LOBBY with no_spatial_slot",
        not state(3).sessionId and state(3).errorCode == "no_spatial_slot")

    -- Move session 1 through PREPARING, then COUNTDOWN, then ACTIVE, then RESULTS while session 2 stays in LOBBY.
    handlers.avalancheStart(context(1), s1)
    check("session 1 entered PREPARING", state(1).phase == "PREPARING")
    assertLobbies("PREPARING keeps 2/2 slots occupied", 2, 0, false)
    handlers.avalancheCreate(context(3), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    check("third session rejected while session 1 is PREPARING",
        not state(3).sessionId and state(3).errorCode == "no_spatial_slot")

    -- Complete pool & participant readiness to enter COUNTDOWN (distinct from PREPARING).
    local prepSession = state(1)
    registerPlannedProps(prepSession)
    startReady(1, s1, prepSession.round)
    local task1 = #scheduled
    check("session 1 entered COUNTDOWN", state(1).phase == "COUNTDOWN")
    assertLobbies("COUNTDOWN keeps 2/2 slots occupied", 2, 0, false)
    handlers.avalancheCreate(context(3), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    check("third session rejected while session 1 is COUNTDOWN",
        not state(3).sessionId and state(3).errorCode == "no_spatial_slot")

    finishCountdown(task1)
    check("session 1 entered ACTIVE", state(1).phase == "ACTIVE")
    assertLobbies("ACTIVE + LOBBY keeps 2/2 slots occupied", 2, 0, false)
    handlers.avalancheCreate(context(3), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    check("third session rejected while session 1 is ACTIVE",
        not state(3).sessionId and state(3).errorCode == "no_spatial_slot")

    local round1 = state(1).round
    mockTime = mockTime + 2
    handlers.avalancheFinish(context(1), s1, round1, 2000)
    check("session 1 entered RESULTS", state(1).phase == "RESULTS")
    assertLobbies("RESULTS + LOBBY keeps 2/2 slots occupied with drainingSlots=1", 2, 1, false)
    handlers.avalancheCreate(context(3), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    check("third session rejected while session 1 is in RESULTS",
        not state(3).sessionId and state(3).errorCode == "no_spatial_slot")

    -- Leave session 1: cleanup ticket + drain keep slot 1 reserved without touching session 2.
    handlers.avalancheLeave(context(1), s1)
    check("session 2 stays intact in LOBBY after player 1 leaves", state(2).sessionId == s2 and state(2).phase == "LOBBY")
    assertLobbies("removed session 1 holds slot during cleanup/drain (2/2, canCreate=false)", 2, 1, false)
    handlers.avalancheCreate(context(3), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    check("third session rejected during slotCleanup + drain",
        not state(3).sessionId and state(3).errorCode == "no_spatial_slot")

    -- Ack cleanup while drain timer is still running: slot stays draining.
    confirmCleanup(1)
    assertLobbies("cleanup ACK alone keeps draining slot held until PROP_DRAIN_SECONDS expires", 2, 1, false)
    -- Event ordering: avalancheStateRequest AFTER expiry but BEFORE onSlowUpdate must NOT delete
    -- the drainingSlots entry, otherwise onSlowUpdate would skip the broadcast & Football notify.
    local savedFbGrid = services_footballGrid
    local fbNotifyCount = 0
    services_footballGrid = {
        conflictsWithArenaBounds = function() return false end,
        pushSessionsList = function() fbNotifyCount = fbNotifyCount + 1 end,
    }
    mockTime = mockTime + 6
    handlers.avalancheStateRequest(context(3))
    do
        local reqLobbies = lastMessage("avalancheLobbies", 3)
        check("targeted stateRequest sees expired slot free (1/2, canCreate=true)",
            reqLobbies and reqLobbies.occupiedSlots == 1 and reqLobbies.drainingSlots == 0 and reqLobbies.canCreate == true)
        check("targeted stateRequest before onSlowUpdate did not notify Football yet",
            fbNotifyCount == 0)
        assertLobbies("global broadcast is still 2/2 until onSlowUpdate runs", 2, 1, false)
    end
    grid.onSlowUpdate()
    assertLobbies("onSlowUpdate frees expired drain slot to 1/2 and canCreate=true even after stateRequest", 1, 0, true)
    check("onSlowUpdate notifies Football after drain expiry even after prior stateRequest", fbNotifyCount == 1)
    services_footballGrid = savedFbGrid
    check("session 2 remains unaffected when slot 1 frees", state(2).sessionId == s2 and state(2).phase == "LOBBY")

    -- Player 3 can now occupy the freed slot.
    handlers.avalancheCreate(context(3), "Bumps", { difficulty = "easy", poolSize = 4, releaseInterval = 5 })
    check("player 3 creates session in freed slot 1 while session 2 stays intact",
        state(3).sessionId ~= nil and state(3).sessionId ~= s2 and state(2).sessionId == s2)
    assertLobbies("re-occupied slot returns to 2/2 and canCreate=false", 2, 0, false)

    -- Confirm leaving an unused LOBBY holds slot under cleanup until detached cleanup ACK arrives.
    mockTime = mockTime + 10
    handlers.avalancheLeave(context(3), state(3).sessionId)
    assertLobbies("leaving an unused LOBBY holds slot until detached cleanup ACK (2/2)", 2, 1, false)
    confirmCleanup(3)
    assertLobbies("detached cleanup ACK frees slot back to 1/2 and canCreate=true", 1, 0, true)
    grid.clearForMapChange()
end

print("All Avalanche lifecycle regression checks passed.")
