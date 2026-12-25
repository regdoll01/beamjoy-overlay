-- Drive the real Grid request handlers and Runner hooks with in-memory game and network APIs.
local testsDir = debug.getinfo(1, "S").source:sub(2):match("^(.*)[/\\][^/\\]+$") or "."
local root = testsDir .. "/../"

local function noop() end

local function context(id, time)
    return { senderID = id, sender = { playerName = "Player " .. id }, time = time }
end

local collection = {}
collection.__index = collection
local function newCollection()
    return setmetatable({}, collection)
end
function collection:forEach(fn)
    for k, v in pairs(self) do fn(v, k) end
end
function collection:find(fn)
    for k, v in pairs(self) do
        if fn(v, k) then return v end
    end
end
function collection:every(fn)
    return self:find(function(v, k) return not fn(v, k) end) == nil
end
function collection:keys()
    local keys = {}
    for k in pairs(self) do keys[#keys + 1] = k end
    return keys
end
function collection:length()
    return #self:keys()
end
function collection:values()
    local values = {}
    for _, v in pairs(self) do values[#values + 1] = v end
    return values
end
function collection:filter(fn)
    local out = newCollection()
    for k, v in pairs(self) do
        if fn(v, k) then out[k] = v end
    end
    return out
end
function collection:map(fn)
    local out = newCollection()
    for k, v in pairs(self) do out[k] = fn(v, k) end
    return out
end

local function clone(value)
    local out = {}
    for k, v in pairs(value) do out[k] = v end
    return out
end
local function deepcopy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for k, v in pairs(value) do out[k] = deepcopy(v) end
    return out
end
local tableApi = setmetatable({
    clone = clone,
    deepcopy = deepcopy,
    isArray = function(value) return type(value) == "table" end,
    forEach = collection.forEach,
    find = collection.find,
    includes = function(list, value)
        return collection.find(list, function(item) return item == value end) ~= nil
    end,
    filter = function(list, fn)
        local out = {}
        for i, v in ipairs(list) do
            if fn(v, i) then out[#out + 1] = v end
        end
        return out
    end,
    map = function(list, fn)
        local out = {}
        for i, v in ipairs(list) do out[i] = fn(v, i) end
        return out
    end,
    random = function(list) return list[1] end,
    unpack = unpack,
}, { __index = table })

local function loadModule(path, env)
    env.table = tableApi
    env.Table = newCollection
    return setfenv(assert(loadfile(root .. path)), setmetatable(env, { __index = _G }))()
end

local checks = 0
local function check(label, condition)
    assert(condition, label)
    checks = checks + 1
    print("PASS " .. label)
end

local now = 100
local serverTasks, rx, snapshots, finishCount = {}, {}, {}, {}
local lobbyOptions = {
    usePredefinedSpawns = false, gridReadyTimeout = 2, vehicleConfirmTimeout = 3, countdown = 4,
    roundDurationSec = 60, deliveryRespawnDelaySec = 3, interceptionRespawnDelaySec = 4,
    deliveryRespawnLimit = 1, interceptionRespawnLimit = 1, cargoRespawnLimit = 1,
    cargoRespawnFreezeSec = 6, overtimeDurationSec = 3, teamAssignMode = "favorDelivery",
}
local arena = {
    enabled = true, deliverySpawns = { {}, {} }, interceptionSpawns = { {}, {} },
    finishPos = { x = 500, y = 0, z = 0 },
}
local nextId = 0
local grid = loadModule("BeamJoyServer/services/escortGrid.lua", {
    GetCurrentTime = function() return now end,
    UUID = function()
        nextId = nextId + 1
        return "escort-test-" .. nextId
    end,
    services_escort = { getArena = function() return arena end },
    services_identity = { getIdentityKey = noop },
    services_permissions = { isStaff = function(name) return name == "Player 1" or name == "Player 2" end },
    services_crews = { pullIn = noop },
    services_races = {},
    services_lang = { get = function(key) return key end },
    services_chatCommands = { addCommand = noop },
    services_chat = { directSend = noop, COLORS = {} },
    services_escortLeaderboard = {
        recordFinishedMatch = function(session)
            finishCount[session.id] = (finishCount[session.id] or 0) + 1
        end,
    },
    utils_async = {
        delayTask = function(fn, delay, name) serverTasks[name] = { fn = fn, at = now + delay } end,
        removeTask = function(name) serverTasks[name] = nil end,
    },
    communications_rx = { addHandler = function(name, fn) rx[name] = fn end },
    communications_tx = {
        ALL_PLAYERS = -1,
        sendToPlayer = function(playerID, event, payload)
            if event == "escortSessionUpdate" then snapshots[playerID] = deepcopy(payload) end
        end,
    },
})
grid.onInit()

local function request(event, id, ...)
    return assert(rx[event], event)(context(id, now), ...)
end
local function taskName(session, suffix)
    return "BJEscortGrid-" .. session.id .. "-" .. suffix
end
local function fire(session, suffix)
    local name = taskName(session, suffix)
    local task = assert(serverTasks[name], name)
    serverTasks[name] = nil
    now = math.max(now, task.at)
    task.fn()
end
local function lobby(mode, players)
    local options = clone(lobbyOptions)
    options.winCondition = mode
    local id = assert(request("escortStart", 1, options))
    for playerID = 2, players do request("escortJoin", playerID, id) end
    return assert(grid.sessions[id])
end
local function countdown(session)
    session.participants:forEach(function(_, id) request("escortReady", id, session.id, true) end)
    fire(session, "readyTimeout")
    assert(session.state == "COUNTDOWN")
end
local function start(session)
    session.participants:forEach(function(_, id) request("escortVehicleConfirmed", id, session.id) end)
    assert(session.countdownTicking)
    assert(not serverTasks[taskName(session, "vehicleConfirm")])
    fire(session, "countdown")
    assert(session.state == "ESCORT")
end
local function round(mode, players)
    local session = lobby(mode, players)
    countdown(session)
    start(session)
    return session
end
local function interceptor(session)
    return assert(session.participants:find(function(p) return p.team == "interception" end)).playerID
end
local function escort(session)
    return assert(session.participants:find(function(p) return p.team == "delivery" and not p.isCargo end)).playerID
end
local function finished(session, winner, reason)
    return session.state == "FINISHED" and session.winner == winner and session.winReason == reason
end

local route = lobby("route", 2)
check("host and join publish LOBBY", snapshots[1].state == "LOBBY" and #snapshots[1].participants == 2)
countdown(route)
local cargo = route.cargoPlayerID
local foe = interceptor(route)
check("all ready enters COUNTDOWN and waits for vehicle ACKs",
    snapshots[cargo].state == "COUNTDOWN" and not snapshots[cargo].countdownTicking)
request("escortVehicleConfirmed", cargo, route.id)
check("a single ACK leaves the countdown waiting", not route.countdownTicking)
request("escortRespawnTick", cargo, route.id)
check("COUNTDOWN reset does not consume a respawn", route.participants[cargo].cargoRespawnCount == 0)
start(route)
local routeStarted = snapshots[cargo]
check("all ACKs start ESCORT without a route deadline", routeStarted.state == "ESCORT" and not route.roundDeadlineAt)
request("escortCargoFinishCrossed", foe, route.id)
check("only the cargo can report arrival", route.state == "ESCORT")
request("escortCargoUpdate", cargo, route.id, 80, -1)
request("escortCargoFinishCrossed", cargo, route.id)
check("uncontested route arrival ends in delivery victory", finished(route, "delivery", "delivered"))
local routeFinished = snapshots[cargo]
fire(route, "cleanup")
check("finished round retires and frees the same players", not grid.sessions[route.id] and not grid.findSessionByParticipant(1))

local timed = round("timed", 2)
check("same players can start a new session", timed.id ~= route.id and timed.state == "ESCORT")
request("escortCargoFinishCrossed", timed.cargoPlayerID, timed.id)
check("timed mode ignores arrival", timed.state == "ESCORT")
now = timed.roundDeadlineAt - 1
grid.onSlowUpdate()
check("timed mode stays active before the deadline", timed.state == "ESCORT")
now = now + 1
grid.onSlowUpdate()
check("surviving the timed deadline awards delivery", finished(timed, "delivery", "cargoSurvived"))
fire(timed, "cleanup")

local contested = round("route", 2)
now = now + 1
request("escortCargoUpdate", contested.cargoPlayerID, contested.id, 80, 5)
request("escortCargoFinishCrossed", contested.cargoPlayerID, contested.id)
check("contested route finish opens overtime", contested.state == "ESCORT" and contested.overtimeDeadlineAt == now + 3)
now = now + 3
grid.onSlowUpdate()
check("surviving route overtime counts as delivery", finished(contested, "delivery", "deliveredOvertime"))
fire(contested, "cleanup")

local gridWipe = lobby("timed", 2)
countdown(gridWipe)
local lateConfirm = serverTasks[taskName(gridWipe, "vehicleConfirm")].fn
fire(gridWipe, "vehicleConfirm")
check("vehicle-confirm timeout starts the countdown without ACKs", gridWipe.countdownTicking)
local waitingCargo, waitingFoe = gridWipe.cargoPlayerID, interceptor(gridWipe)
local lateCountdown = serverTasks[taskName(gridWipe, "countdown")].fn
request("escortLeave", waitingFoe, gridWipe.id)
check("last interceptor leaving during COUNTDOWN awards delivery",
    finished(gridWipe, "delivery", "interceptionWipedOut") and not gridWipe.startedAt)
lateConfirm()
lateCountdown()
request("escortVehicleConfirmed", waitingCargo, gridWipe.id)
grid.onSlowUpdate()
check("late timer and ACK preserve the final result and record it once",
    finished(gridWipe, "delivery", "interceptionWipedOut") and not gridWipe.startedAt and
    finishCount[gridWipe.id] == 1 and not gridWipe.participants[waitingCargo].vehicleConfirmed)
fire(gridWipe, "cleanup")

local interceptorWipe = round("timed", 2)
local target = interceptor(interceptorWipe)
request("escortRespawnTick", target, interceptorWipe.id)
check("first interceptor respawn reaches the limit without elimination",
    interceptorWipe.participants[target].respawnCount == 1 and not interceptorWipe.participants[target].eliminated)
request("escortRespawnTick", target, interceptorWipe.id)
check("interceptor elimination in ESCORT awards delivery",
    finished(interceptorWipe, "delivery", "interceptionWipedOut"))
fire(interceptorWipe, "cleanup")

-- Normal cargo loss has its own reason. The staff team command allows a cargo-free delivery
-- roster so we can exercise deliveryWipedOut separately through the actual leave handler.
local deliveryWipe = round("timed", 2)
grid.chatEscort(context(2, now), { "debug", "team", "delivery" })
grid.chatEscort(context(1, now), { "debug", "team", "interception" })
request("escortLeave", 2, deliveryWipe.id)
check("delivery team wipeout in ESCORT awards interception",
    finished(deliveryWipe, "interception", "deliveryWipedOut"))
fire(deliveryWipe, "cleanup")

local departed = round("timed", 2)
grid.onPlayerDisconnect(departed.cargoPlayerID)
check("cargo disconnect ends the match and clears the cargo slot",
    finished(departed, "interception", "cargoLeft") and departed.cargoPlayerID == nil)
fire(departed, "cleanup")

local respawn = round("timed", 3)
local respawnCargo, guard = respawn.cargoPlayerID, escort(respawn)
local guardStarted = snapshots[guard]
local cargoStarted = snapshots[respawnCargo]
request("escortRespawnTick", guard, respawn.id)
local guardAtLimit = snapshots[guard]
request("escortRespawnTick", respawnCargo, respawn.id)
local cargoAtLimit = snapshots[respawnCargo]
check("cargo respawn has a separate counter and six-second grace",
    respawn.participants[respawnCargo].cargoRespawnCount == 1 and
    respawn.participants[respawnCargo].respawnCount == 0 and
    respawn.participants[respawnCargo].cargoRespawnGraceUntil == now + 6)
request("escortCargoUpdate", respawnCargo, respawn.id, 0, -1)
grid.onSlowUpdate()
check("low speed during cargo respawn grace cannot detonate the cargo",
    respawn.state == "ESCORT" and respawn._speedDropSince == nil)
request("escortRespawnTick", respawnCargo, respawn.id)
check("cargo exceeding its limit immediately awards interception",
    finished(respawn, "interception", "cargoDestroyed"))
local guardFinished = snapshots[guard]
local cargoFinished = snapshots[respawnCargo]
fire(respawn, "cleanup")

local cancelled = lobby("timed", 3)
request("escortCancel", 3, cancelled.id)
check("non-host and non-staff cannot cancel", grid.sessions[cancelled.id] == cancelled)
request("escortReady", 1, cancelled.id, true)
request("escortReady", 2, cancelled.id, true)
fire(cancelled, "gridTimeout")
check("grid timeout drops unready participants and starts COUNTDOWN",
    cancelled.state == "COUNTDOWN" and cancelled.participants[3] == nil)
local cancelledTimer = serverTasks[taskName(cancelled, "vehicleConfirm")].fn
request("escortCancel", 1, cancelled.id)
cancelledTimer()
check("host cancel removes timers and publishes no result",
    not grid.sessions[cancelled.id] and not serverTasks[taskName(cancelled, "vehicleConfirm")] and not finishCount[cancelled.id])

local reset = { RECOVER = "recover_vehicle", REPAIR = "repairVehicleHere", FLIP_UPRIGHT = "flipVehicleUpright" }
local allowed = { reset.RECOVER, reset.REPAIR, reset.FLIP_UPRIGHT }
local function client(playerID, frozen)
    local name = "Player " .. playerID
    local hooks, sent, ui, tasks = {}, {}, {}, {}
    local reasons = { respawn = true, zone = true, nonRacer = true }
    local veh = { vid = playerID, ownerName = name, isLocal = true, finishDistance = 1000,
        veh = { jbeam = "test", froze = frozen and "1" or "0", getVelocity = function()
            return { length = function() return 20 end }
        end } }
    local cameraName = "orbit"
    local changes = { freeze = 0, ghost = 0, notices = 0 }
    local queue = false
    local vehicles = newCollection()
    local runner = loadModule("BeamJoyClient/lua/ge/extensions/beamjoy/escortRunner.lua", {
        GetCurrentTimeMillis = function() return now * 1000 end,
        MPConfig = { getNickname = function() return name end },
        MPVehicleGE = { applyQueuedEvents = noop },
        settings = {
            getValue = function() return queue end,
            setValue = function(_, value) queue = value end,
        },
        extensions = { hook = noop, core_environment = { getGravity = function() return -9.81 end } },
        beamjoy_environment = { data = { gravity = -9.81 } },
        simTimeAuthority = { getPause = function() return false end, get = function() return 1 end },
        LogInfo = noop,
        beamjoy_inputs = { RESET = reset },
        beamjoy_vehicles = {
            vehicles = vehicles, WALKING = "unicycle", getCurrentOwn = function() return veh end,
            getVehicle = function(id) if id == veh.vid then return veh end end,
            getVehiclePositionRotation = function()
                return { distance = function() return veh.finishDistance end }
            end,
            setFreeze = function(id, value)
                assert(id == veh.vid)
                changes.freeze = changes.freeze + 1
                veh.veh.froze = value and "1" or "0"
            end,
            setGhostReason = function(id, reason, value)
                assert(id == veh.vid)
                changes.ghost = changes.ghost + 1
                reasons[reason] = value or nil
            end,
        },
        camera = {
            CAMERAS = { ORBIT = "orbit", EXTERNAL = "external", BIG_MAP = "map", FREE = "free",
                CINEMATIC = "cinematic", STEADYCAM = "steadycam" },
            stopForcedCameras = noop, resetCamera = noop, blockCameras = noop, unblockCameras = noop,
            getCamera = function() return cameraName end,
            setCamera = function(which) cameraName = which end,
        },
        async = { delayTask = function(fn, _, task) tasks[task] = fn end,
            removeTask = function(task) tasks[task] = nil end },
        beamjoy_communications = {
            addHandler = function(event, fn) hooks[event] = fn end,
            send = function(event, ...) sent[event] = { ... } end,
        },
        beamjoy_communications_ui = { addHandler = noop, closeWindow = noop,
            send = function(event, payload) ui[event] = payload end },
        beamjoy_lang = { translate = function(key) return key end },
        beamjoy_notices = { results = function() changes.notices = changes.notices + 1 end },
        vec3 = function() return {} end,
    })
    runner.onInit()
    return runner, hooks.escortSessionUpdate, veh, reasons, changes, tasks, sent, ui
end

local function authorize(runner, kind)
    local requestState = { state = true }
    runner.onBJRequestCurrentVehicleReset(requestState, kind)
    return requestState.state
end

local runner, push, veh, reasons, changes, tasks, sent, ui = client(guard, false)
push(guardStarted)
tasks.BJEscortReleaseFreeze()
for _, kind in ipairs(allowed) do
    check(kind .. " is allowed in ESCORT before penalty or limit", authorize(runner, kind))
end
check("ESCORT denies unlisted reset types",
    not authorize(runner, "recover_vehicle_alt") and not authorize(runner, "recover_to_last_road") and
    not authorize(runner, "reload_vehicle") and not authorize(runner, "unknown"))
runner.onVehicleResetted(veh.vid)
check("delivery reset reports to Grid and starts a three-second local pause",
    sent.escortRespawnTick[1] == guardStarted.id and ui.BJEscortHud.respawnSecondsLeft == 3 and
    veh.veh.froze == "1" and reasons.escortRespawn)
now = now + 2
runner.onUpdate()
check("reset blocked before the penalty expires", not authorize(runner, reset.RECOVER) and
    ui.BJEscortHud.respawnSecondsLeft == 1)
now = now + 1
runner.onUpdate()
check("penalty expiry releases Escort freeze and allows reset while under the limit",
    authorize(runner, reset.REPAIR) and veh.veh.froze == "0" and not reasons.escortRespawn)
push(guardAtLimit)
check("server snapshot at delivery limit denies another reset", not authorize(runner, reset.FLIP_UPRIGHT))
push(guardFinished)

local cargoRunner, pushCargo, cargoVeh, cargoReasons, cargoChanges, cargoTasks, cargoSent, cargoUi =
    client(respawnCargo, false)
pushCargo(cargoStarted)
cargoTasks.BJEscortReleaseFreeze()
cargoRunner.onVehicleResetted(cargoVeh.vid)
check("cargo gets its own six-second pause and the same server ACK path",
    cargoSent.escortRespawnTick[1] == cargoStarted.id and cargoUi.BJEscortHud.respawnSecondsLeft == 6 and
    cargoVeh.veh.froze == "1" and cargoReasons.escortRespawn and not authorize(cargoRunner, reset.FLIP_UPRIGHT))
pushCargo(cargoAtLimit)
pushCargo(cargoFinished)
check("FINISHED during a respawn releases the Escort-owned freeze and ghost",
    cargoVeh.veh.froze == "0" and not cargoReasons.escort and not cargoReasons.escortRespawn and
    cargoReasons.respawn and cargoReasons.zone and cargoReasons.nonRacer)
local freezeCalls, ghostCalls = cargoChanges.freeze, cargoChanges.ghost
pushCargo(cargoFinished)
check("duplicate FINISHED refreshes HUD without repeating cleanup or result notice",
    cargoChanges.freeze == freezeCalls and cargoChanges.ghost == ghostCalls and cargoChanges.notices == 1 and
    cargoUi.BJEscortHud.state == "FINISHED" and cargoUi.BJEscortInfo.winReason == "cargoDestroyed")

local locked, pushLocked, lockedVeh, lockedReasons, lockedChanges, _, lockedSent = client(cargo, true)
local countdownSnapshot = deepcopy(routeStarted)
countdownSnapshot.state = "COUNTDOWN"
countdownSnapshot.countdownTicking = false
pushLocked(countdownSnapshot)
check("COUNTDOWN confirms the vehicle and owns the Escort ghost", lockedSent.escortVehicleConfirmed[1] == routeStarted.id
    and lockedReasons.escort)
for _, kind in ipairs(allowed) do
    check(kind .. " is blocked during COUNTDOWN", not authorize(locked, kind))
end
locked.onVehicleResetted(lockedVeh.vid)
check("COUNTDOWN publishes no respawn event", not lockedSent.escortRespawnTick)
local eliminated = deepcopy(routeStarted)
for _, p in ipairs(eliminated.participants) do
    if p.playerID == cargo then p.eliminated = true end
end
pushLocked(eliminated)
check("elimination adds its own ghost reason", lockedReasons.escortEliminated)
pushLocked(routeFinished)
check("FINISHED preserves a foreign freeze and every foreign ghost reason",
    lockedVeh.veh.froze == "1" and lockedChanges.freeze == 0 and
    lockedReasons.respawn and lockedReasons.zone and lockedReasons.nonRacer and
    not lockedReasons.escort and not lockedReasons.escortEliminated)

local limitRunner, pushLimit = client(respawnCargo, false)
pushLimit(cargoAtLimit)
check("server snapshot at cargo limit denies another reset even without a local pause",
    not authorize(limitRunner, reset.RECOVER))

local routeRunner, pushRoute, routeVeh, _, _, _, routeSent = client(cargo, false)
pushRoute(routeStarted)
routeRunner.onUpdate()
check("cargo outside the finish sends no arrival event", not routeSent.escortCargoFinishCrossed)
routeVeh.finishDistance = 0
routeRunner.onUpdate()
check("cargo inside the finish reports arrival", routeSent.escortCargoFinishCrossed[1] == routeStarted.id)
routeSent.escortCargoFinishCrossed = nil
routeRunner.onUpdate()
check("remaining inside the finish does not repeat arrival", not routeSent.escortCargoFinishCrossed)

print("PASS Escort lifecycle regression (" .. checks .. " assertions)")
