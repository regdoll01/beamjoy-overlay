-- === FILE: BeamJoyServer/services/escort.lua ===
--- Escort arena definition (static, per-map): one arena per map, mirroring services/hunter.lua's
--- own split (services/escortGrid.lua owns live session instances).
---
--- Ported to BeamJoy 2.0 (BeamJoy-Revived) : the data layer follows services/derby.lua's 2.0
--- conventions (dao_activity.get/save(map, "escort"), onBJRequestCache -> caches.escortArena,
--- EditEscortArenas permission gate, pushCacheToAll broadcast), while the whole escort gameplay
--- contract (winCondition timed/route, anti-camp, cargo respawn, team assignment) is unchanged
--- from 1.10.7 and lives in escortGrid.lua.
---
--- Two win conditions, both selected through defaults.winCondition :
---
--- "timed" (default, "Chase Clock") : there is no route and no finish line. An arena is nothing but
--- a pair of spawn lists (delivery / interception) plus its own host-configurable defaults, exactly
--- the way hunter.lua's own arena only carries hunterSpawns/preySpawns. The objective IS the clock.
---
--- Two teams: "delivery" (one member of which is the flagged cargo) and "interception". In timed
--- mode delivery wins by surviving : the cargo simply has to still be alive when
--- defaults.roundDurationSec expires (winReason cargoSurvived). Interception wins by holding the
--- cargo down : a cargo that stays under defaults.minSpeed for defaults.speedTimeoutSec seconds in
--- a row detonates (winReason speedTimeout). That anti-camp check is proximity-INDEPENDENT — it
--- never looks at where the interceptors are, only at how long the cargo has been crawling/standing
--- still. Destroying the cargo outright is an immediate interception win as well (winReason
--- cargoDestroyed), in BOTH modes, and never spawns the cargo back.
---
--- Team sizes are dynamic and configurable (see defaults.teamAssignMode): with an odd roster, one
--- side gets the extra player.
---
--- "Route" mode is opt-in through defaults.winCondition == "route" : the arena then carries its OWN
--- finish points (arena.finishGates, the same {pos, dir} shape as the spawn lists). Legacy arenas
--- that predate that field still resolve through arena.finishPos / arena.raceId (see
--- escortGrid.lua's resolveFinish for the precedence). There is no chain of gates/checkpoints to
--- clear — the objective is a single resolved finish point plus defaults.finishRadius, and the
--- actual radius detection runs on the CARGO'S CLIENT (see escortGrid.lua's resolveFinish /
--- escortCargoFinishCrossed) : the server only decides where that point is and confirms the reported
--- arrival. Reaching it wins the round for delivery (delivered, or deliveredOvertime when an
--- interceptor contested the finish) instead of surviving a round-length timer. The anti-camp speed
--- rule, cargoDestroyed and the team-wipeout checks are shared by both modes.

---@class BJEscortSpawn
---@field pos {x: number, y: number, z: number}
---@field dir {x: number, y: number, z: number}

---@alias BJEscortTeam "delivery"|"interception"
---@alias BJEscortTeamAssignMode "random"|"favorDelivery"|"favorInterception"

---@class BJEscortDefaults host-configurable at start time, same override->default->fallback
---resolution pattern services/hunterGrid.lua's buildSettings already established
---@field minSpeed number? km/h anti-camp floor : a cargo that stays under this speed for
---speedTimeoutSec seconds in a row detonates, no matter how far the interceptors are
---(proximity-INDEPENDENT) ; default 30
---@field speedTimeoutSec number? seconds the cargo may stay continuously under minSpeed before
---detonating ; default 5
---@field teamAssignMode BJEscortTeamAssignMode? which side gets the extra player on an odd roster ;
---"random" (default) : coin-flip ; "favorDelivery" / "favorInterception" : that side always wins
---the extra slot
---@field cargoVehiclePresetId integer? optional BJVehiclePreset restricting the cargo vehicle ;
---nil = free choice
---@field deliveryVehiclePresetId integer? optional preset restricting the rest of the delivery
---team's vehicles ; nil = free choice
---@field interceptionVehiclePresetId integer? optional preset restricting interception vehicles ;
---nil = free choice
---@field deliveryRespawnEnabled boolean? whether non-cargo delivery members may respawn at all ;
---default true. The cargo never uses this path : ordinary cargo resets go through the dedicated
---cargoRespawn* settings below, and cargo destruction always ends the round (cargoDestroyed)
---@field deliveryRespawnDelaySec number? seconds frozen/held after a non-cargo delivery member's
---reset/crash ; default 10
---@field deliveryRespawnLimit integer? max respawns per non-cargo delivery participant per round
---(nil = unlimited) ; default nil
---@field interceptionRespawnEnabled boolean? whether interception members may respawn ; default true
---@field interceptionRespawnDelaySec number? seconds frozen/held after an interception member's
---reset/crash ; default 10
---@field interceptionRespawnLimit integer? max respawns per interception participant per round
---(nil = unlimited) ; default nil
---@field overtimeDistanceM number? meters ; proximity radius of the overtime window only — it
---never arms the anti-camp detonation, which is proximity-independent. "timed" : the final-stretch
---indicator arms when the closest reported interceptor is inside this radius AND the round clock is
---inside overtimeDurationSec. "route" : delivery only enters the contested-finish window when the
---finish was reported with an interceptor inside this radius ; default 200
---@field overtimeDurationSec number? seconds, mode-specific : "timed" is the length of that
---final-stretch HUD indicator (purely visual, it never decides the winner) ; "route" is how long the
---cargo has to survive after a contested finish before delivery is credited with deliveredOvertime ;
---default 30
---@field gridTimeout integer? hard lobby deadline, seconds ; default 180
---@field gridReadyTimeout integer? lobby floor once everyone is ready, seconds ; default 10
---@field countdown integer? seconds ; default 10
---@field vehicleConfirmTimeout integer? hard ceiling on the pre-round vehicle-confirm wait ;
---default 20, mirroring Hunter's own
---@field roundDurationSec number? hard round-length ceiling, seconds ; timer starts at ESCORT ;
---default 600 (60..1800). Cargo alive when it expires => delivery wins (cargoSurvived). Only used
---when winCondition == "timed" : route mode has no round-length timer
---@field winCondition ("timed"|"route")? "timed" (default) : the cargo wins by surviving
---roundDurationSec (Chase Clock). "route" : the cargo wins by reaching the resolved finish point :
---the arena's own finishGates list when it has one, else the legacy arena.finishPos, else the finish
---gate of the race referenced by arena.raceId. The finish is reduced to a single point + radius, and
---the radius test itself runs on the cargo's own client
---@field randomizeVehiclePool boolean? when a vehicle-pool restriction is set, force-spawn each
---participant a random matching entry instead of steering them to the picker ; default false
---@field usePredefinedSpawns boolean? when false, players are left where they are at round start
---(the COUNTDOWN transition) instead of being teleported to the arena's spawn points ; default true
---@field finishRadius number? meters, route mode : radius around the resolved finish point that
---counts as reached. Only the server-published value — the actual detection is client-side, on the
---cargo's own client ; default 30
---@field spawnFinishClearanceM number? meters, route mode : minimum distance from the round's finish
---that a delivery spawn needs to sit at to be a candidate cargo anchor. Every spawn outside it is a
---valid anchor and one is picked at random (so rounds do not always start from the same corner) ;
---when no spawn is that far out, the farthest one still wins. Spawn-selection heuristic only : it
---never rejects a round and has no effect in timed mode (no finish) ; default 750
---@field cargoRespawnEnabled boolean? whether the cargo may respawn after an ordinary reset/crash
---(escortRespawnTick's cargo branch : cargoRespawnLimit + cargoRespawnFreezeSec), enforced
---client-side like the other respawn settings ; default false. It does NOT cover destruction :
---escortCargoDestroyed always ends the round with cargoDestroyed
---@field cargoRespawnLimit integer? max cargo respawns per round through that ordinary reset path
---(nil = unlimited) ; exceeding it ends the round with cargoDestroyed. Default 1
---@field cargoRespawnFreezeSec number? seconds the cargo is frozen after respawning ; the same span
---doubles as an anti-camp grace (cargoRespawnGraceUntil) so the freshly reset cargo is not
---instantly re-detonated ; default 10
---@field cargoRespawnBlockDistanceM number? meters ; the cargo may not respawn while the nearest
---interceptor is within this distance. Carried by the server but CHECKED ON THE CLIENT (escortRunner
---owns that restriction) ; default 150

---@class BJEscortArena
---@field enabled boolean
---@field finishGates BJEscortSpawn[] own finish points (route mode) ; the FIRST one is the round's
---finish (a list is a set of authored finish points, resolved deterministically so an admin always
---knows where a round ends). Same {pos, dir} shape as the spawn lists, dir optional in practice.
---Empty for timed arenas and for legacy arenas that still use finishPos / raceId
---@field raceId integer? legacy reference into the current map's races; only used when
---winCondition=="route", and only as a LAST-RESORT finish source (finishGates/finishPos win) plus
---the route name/preview and the race's own start grid for route delivery spawns — there is no
---gate-by-gate progression
---@field finishPos {x:number,y:number,z:number}? legacy single manual finish point (route mode),
---honoured only when finishGates is empty (point + radius, detected on the cargo's client)
---@field deliverySpawns BJEscortSpawn[]
---@field interceptionSpawns BJEscortSpawn[]
---@field defaults BJEscortDefaults

local M = {
    -- services_hunter : no longer called directly by this file (the 1.10.7 arena importer reused its
    -- quatToFlatDir, and escort's own importer is still a stub) ; kept declared so the legacy-spawn
    -- import path can keep using the already-verified conversion instead of re-deriving it.
    -- services_races : route mode still accepts a race id as a LEGACY finish source (finishGates and
    -- finishPos win over it) and ships its name/gates for the client preview + its start grid for
    -- route delivery spawns, never a gate sequence the round walks through.
    -- services_vehiclePresets : sanitizeArena validates the optional cargo/delivery/interception
    -- preset ids, so the dependency has to be declared here (not just in escortGrid.lua)
    dependencies = { "dao_activity", "dao_bundled", "services_core", "services_hunter",
        "services_races", "services_vehiclePresets" },

    ACTIVITY_TYPE = "escort",

    -- 2 per team is enough to be functionally meaningful (1 cargo + 1 escort, 1+ interceptors),
    -- matching this fork's own Hunter MIN_* convention of "smallest floor that actually works"
    MIN_DELIVERY_SPAWNS = 2,
    MIN_INTERCEPTION_SPAWNS = 2,

    ---@type BJEscortArena?
    data = nil,
}

---@param arena BJEscortArena
---@return string? error
local function sanitizeArena(arena)
    if type(arena) ~= "table" then return "Invalid arena data" end
    if not table.isArray(arena.deliverySpawns) then arena.deliverySpawns = {} end
    if not table.isArray(arena.interceptionSpawns) then arena.interceptionSpawns = {} end

    if table.any(arena.deliverySpawns, function(s)
            return type(s.pos) ~= "table" or type(s.dir) ~= "table"
        end) then
        return "Invalid delivery spawn data"
    elseif table.any(arena.interceptionSpawns, function(s)
            return type(s.pos) ~= "table" or type(s.dir) ~= "table"
        end) then
        return "Invalid interception spawn data"
    end

    arena.enabled = arena.enabled == true
    arena.raceId = tonumber(arena.raceId) or nil
    -- route mode finish points: the arena's OWN gates, same {pos, dir} shape as the spawn lists.
    -- Normalized entry by entry (numbers only) so resolveFinish never sees half-formed coordinates;
    -- a malformed entry rejects the save instead of being silently dropped (a dropped gate would
    -- quietly move the round's finish somewhere the admin never placed it). A non-array value is
    -- treated as "no gates", which is also what legacy arenas saved before this field look like.
    local finishGates = {}
    if table.isArray(arena.finishGates) then
        for _, gate in ipairs(arena.finishGates) do
            if type(gate) ~= "table" or type(gate.pos) ~= "table" or
                not tonumber(gate.pos.x) or not tonumber(gate.pos.y) or not tonumber(gate.pos.z) then
                return "Invalid finish gate data"
            end
            local normalized = {
                pos = {
                    x = tonumber(gate.pos.x),
                    y = tonumber(gate.pos.y),
                    z = tonumber(gate.pos.z),
                },
            }
            if type(gate.dir) == "table" and tonumber(gate.dir.x) and tonumber(gate.dir.y) and
                tonumber(gate.dir.z) then
                normalized.dir = {
                    x = tonumber(gate.dir.x),
                    y = tonumber(gate.dir.y),
                    z = tonumber(gate.dir.z),
                }
            end
            table.insert(finishGates, normalized)
        end
    end
    arena.finishGates = finishGates
    -- legacy single finish point: still honoured by resolveFinish when finishGates is empty, so it
    -- is normalized (numbers only) and dropped entirely when it is not a full numeric vector
    local finishPos = arena.finishPos
    if type(finishPos) == "table" and tonumber(finishPos.x) and tonumber(finishPos.y) and
        tonumber(finishPos.z) then
        arena.finishPos = {
            x = tonumber(finishPos.x),
            y = tonumber(finishPos.y),
            z = tonumber(finishPos.z),
        }
    else
        arena.finishPos = nil
    end

    -- winCondition has to be normalized BEFORE the enabled block below, because that block validates
    -- the route when (and only when) the arena is being switched to route mode
    arena.defaults = arena.defaults or {}
    if arena.defaults.winCondition ~= "route" and arena.defaults.winCondition ~= "timed" then
        arena.defaults.winCondition = "timed"
    end

    if arena.enabled then
        if #arena.deliverySpawns < M.MIN_DELIVERY_SPAWNS then
            return string.format("Enabling requires at least %d delivery spawns", M.MIN_DELIVERY_SPAWNS)
        end
        if #arena.interceptionSpawns < M.MIN_INTERCEPTION_SPAWNS then
            return string.format("Enabling requires at least %d interception spawns", M.MIN_INTERCEPTION_SPAWNS)
        end
        -- route mode needs a finish: an arena finish gate OR a legacy manual point OR a resolvable
        -- race (any one of them is enough, so existing arenas keep working untouched)
        if arena.defaults.winCondition == "route" then
            local hasRace = arena.raceId and services_races.getById(arena.raceId)
            local hasManual = arena.finishPos ~= nil
            local hasGate = #arena.finishGates > 0
            if not hasRace and not hasManual and not hasGate then
                return "Enabling route mode requires a finish gate, a finish point or a valid race"
            end
        end
    end

    arena.defaults.minSpeed = math.max(1, tonumber(arena.defaults.minSpeed) or 30)
    arena.defaults.speedTimeoutSec = math.max(1, tonumber(arena.defaults.speedTimeoutSec) or 5)
    if arena.defaults.teamAssignMode ~= "favorDelivery" and
        arena.defaults.teamAssignMode ~= "favorInterception" then
        arena.defaults.teamAssignMode = "random"
    end
    if arena.defaults.cargoVehiclePresetId ~= nil then
        arena.defaults.cargoVehiclePresetId = tonumber(arena.defaults.cargoVehiclePresetId)
        if not arena.defaults.cargoVehiclePresetId or
            not services_vehiclePresets.getById(arena.defaults.cargoVehiclePresetId) then
            arena.defaults.cargoVehiclePresetId = nil
        end
    end
    if arena.defaults.deliveryVehiclePresetId ~= nil then
        arena.defaults.deliveryVehiclePresetId = tonumber(arena.defaults.deliveryVehiclePresetId)
        if not arena.defaults.deliveryVehiclePresetId or
            not services_vehiclePresets.getById(arena.defaults.deliveryVehiclePresetId) then
            arena.defaults.deliveryVehiclePresetId = nil
        end
    end
    if arena.defaults.interceptionVehiclePresetId ~= nil then
        arena.defaults.interceptionVehiclePresetId = tonumber(arena.defaults.interceptionVehiclePresetId)
        if not arena.defaults.interceptionVehiclePresetId or
            not services_vehiclePresets.getById(arena.defaults.interceptionVehiclePresetId) then
            arena.defaults.interceptionVehiclePresetId = nil
        end
    end
    arena.defaults.deliveryRespawnEnabled = arena.defaults.deliveryRespawnEnabled ~= false
    arena.defaults.deliveryRespawnDelaySec = math.max(0, tonumber(arena.defaults.deliveryRespawnDelaySec) or 10)
    if arena.defaults.deliveryRespawnLimit ~= nil then
        arena.defaults.deliveryRespawnLimit = math.max(0, math.floor(tonumber(arena.defaults.deliveryRespawnLimit) or 0))
    end
    arena.defaults.interceptionRespawnEnabled = arena.defaults.interceptionRespawnEnabled ~= false
    arena.defaults.interceptionRespawnDelaySec = math.max(0,
        tonumber(arena.defaults.interceptionRespawnDelaySec) or 10)
    if arena.defaults.interceptionRespawnLimit ~= nil then
        arena.defaults.interceptionRespawnLimit = math.max(0,
            math.floor(tonumber(arena.defaults.interceptionRespawnLimit) or 0))
    end
    arena.defaults.cargoRespawnEnabled = arena.defaults.cargoRespawnEnabled == true
    if arena.defaults.cargoRespawnLimit ~= nil then
        arena.defaults.cargoRespawnLimit = math.max(0, math.floor(tonumber(arena.defaults.cargoRespawnLimit) or 0))
    end
    arena.defaults.cargoRespawnFreezeSec = math.max(0, tonumber(arena.defaults.cargoRespawnFreezeSec) or 10)
    arena.defaults.cargoRespawnBlockDistanceM = math.max(0, tonumber(arena.defaults.cargoRespawnBlockDistanceM) or 150)
    arena.defaults.overtimeDistanceM = math.max(0, tonumber(arena.defaults.overtimeDistanceM) or 200)
    arena.defaults.overtimeDurationSec = math.max(1, tonumber(arena.defaults.overtimeDurationSec) or 30)
    arena.defaults.gridTimeout = math.max(10, tonumber(arena.defaults.gridTimeout) or 180)
    arena.defaults.gridReadyTimeout = math.max(0, tonumber(arena.defaults.gridReadyTimeout) or 10)
    arena.defaults.countdown = math.clamp(tonumber(arena.defaults.countdown) or 10, 0, 600)
    arena.defaults.vehicleConfirmTimeout = math.max(3, tonumber(arena.defaults.vehicleConfirmTimeout) or 20)
    arena.defaults.roundDurationSec = math.clamp(tonumber(arena.defaults.roundDurationSec) or 600, 60, 1800)
    arena.defaults.finishRadius = math.clamp(tonumber(arena.defaults.finishRadius) or 30, 5, 200)
    -- route mode spawn anchor clearance (see escortGrid.assignSpawns). Arenas saved before this field
    -- existed simply get the 750 m default, which keeps their previous "start far from the finish"
    -- behaviour instead of silently starting the cargo on top of the finish line.
    arena.defaults.spawnFinishClearanceM = math.max(0, tonumber(arena.defaults.spawnFinishClearanceM) or 750)
    arena.defaults.randomizeVehiclePool = arena.defaults.randomizeVehiclePool == true
    arena.defaults.usePredefinedSpawns = arena.defaults.usePredefinedSpawns ~= false
end

--- push the escort cache keys to every connected player, the same broadcast derby.lua does after
--- every save/load so an editor and a lobby never disagree with the server
local function pushCacheToAll()
    services_players.players:forEach(function(p)
        local caches = {}
        M.onBJRequestCache(caches)
        communications_tx.sendToPlayer(p.playerID, "sendCache", caches)
    end)
end

local function loadData()
    M.data = dao_activity.get(services_core.getCurrentMap(), M.ACTIVITY_TYPE)
    if M.data and M.data.enabled then
        -- Defensive backfill, same reasoning as hunter.lua's own loadData: an arena that was saved
        -- enabled but whose spawn lists are too small to ever host a round is disabled here so the
        -- chat/UI never offers to start something that cannot work.
        if not table.isArray(M.data.deliverySpawns) or not table.isArray(M.data.interceptionSpawns)
            or #M.data.deliverySpawns < M.MIN_DELIVERY_SPAWNS
            or #M.data.interceptionSpawns < M.MIN_INTERCEPTION_SPAWNS then
            M.data.enabled = false
        end
    end
    pushCacheToAll()
end

local function saveData()
    dao_activity.save(services_core.getCurrentMap(), M.ACTIVITY_TYPE, M.data)
end

--- auto-imports this mod's own bundled default escort arena for a map that doesn't have one saved
--- yet, mirroring hunter.lua's own seedBundledHunterArena exactly
local function seedBundledEscortArena()
    for _, mapName in ipairs(dao_bundled.listMapsForType(M.ACTIVITY_TYPE)) do
        if not dao_bundled.isSeeded(mapName, M.ACTIVITY_TYPE, "arena") then
            if dao_activity.get(mapName, M.ACTIVITY_TYPE) == nil then
                local bundled = dao_bundled.get(mapName, M.ACTIVITY_TYPE)
                if type(bundled) == "table" then
                    local candidate = table.deepcopy(bundled)
                    local err = sanitizeArena(candidate)
                    if err then
                        LogError(string.format(
                            "seedBundledEscortArena: %s failed sanitation: %s", mapName, err))
                    else
                        dao_activity.save(mapName, M.ACTIVITY_TYPE, candidate)
                        LogInfo(string.format("seedBundledEscortArena: seeded %s", mapName))
                    end
                end
            else
                LogInfo(string.format(
                    "seedBundledEscortArena: skipped %s, already has an arena", mapName))
            end
            dao_bundled.markSeeded(mapName, M.ACTIVITY_TYPE, "arena")
        end
    end
end

--- Seeds an Escort arena for any map that already has a bundled Infected arena but no Escort arena
--- yet, by copying the Infected spawns with the two teams swapped : delivery (cargo + escorts, all
--- starting together) uses the infected points, which cluster the group; interception (the pursuers)
--- uses the survivor points, which are scattered around the map. This is how the mode "attaches" to
--- new maps without hand-placing Escort spawns: the admin can still open the Escort editor
--- afterwards and move/add their own spawns, exactly like a hand-authored arena.
--- Runs once per map, tracked by the same bundledSeedLedger every other seed step uses, so an admin
--- deliberately deleting their own Escort arena later never gets it silently recreated.
local function seedEscortFromInfected()
    local seededCurrentMap = false
    for _, mapName in ipairs(dao_bundled.listMapsForType("infected")) do
        if not dao_bundled.isSeeded(mapName, M.ACTIVITY_TYPE, "fromInfected") then
            if dao_activity.get(mapName, M.ACTIVITY_TYPE) == nil then
                local infected = dao_bundled.get(mapName, "infected")
                if type(infected) == "table"
                    and table.isArray(infected.survivorSpawns)
                    and table.isArray(infected.infectedSpawns) then
                    local candidate = {
                        enabled = infected.enabled == true,
                        -- delivery = cargo + escorts together -> infected points (tight cluster) ;
                        -- interception = pursuers spread out -> survivor points
                        deliverySpawns = table.deepcopy(infected.infectedSpawns),
                        interceptionSpawns = table.deepcopy(infected.survivorSpawns),
                        defaults = {},
                    }
                    local err = sanitizeArena(candidate)
                    if err and candidate.enabled then
                        -- sanitizeArena refuses to enable an arena below MIN_*_SPAWNS: keep the
                        -- copied spawns anyway, saved disabled so an admin can finish it by hand
                        candidate.enabled = false
                        err = sanitizeArena(candidate)
                    end
                    if err then
                        LogError(string.format(
                            "seedEscortFromInfected: %s failed sanitation: %s", mapName, err))
                    else
                        dao_activity.save(mapName, M.ACTIVITY_TYPE, candidate)
                        seededCurrentMap = seededCurrentMap or mapName == services_core.getCurrentMap()
                        LogInfo(string.format(
                            "seedEscortFromInfected: seeded %s from infected spawns", mapName))
                    end
                end
            else
                LogInfo(string.format(
                    "seedEscortFromInfected: skipped %s, already has an escort arena", mapName))
            end
            dao_bundled.markSeeded(mapName, M.ACTIVITY_TYPE, "fromInfected")
        end
    end
    -- this step runs after loadData() in onInit, so re-read the map we're actually on instead of
    -- showing nothing until the next map change
    if seededCurrentMap then loadData() end
end

---@param caches table
local function onBJRequestCache(caches)
    caches.escortArena = M.data
    -- route mode : ship the arena's resolved race so the client editor / HUD can name it and preview
    -- the route without a second round-trip. Informational only : the round objective is the single
    -- resolved finish point (see escortGrid.lua's resolveFinish), there is no checkpoint progression
    if M.data and M.data.raceId then
        local race = services_races.getById(M.data.raceId)
        if race then
            caches.escortRoute = {
                raceId = race.id,
                name = race.name,
                gates = table.deepcopy(race.gates),
                loopable = race.loopable == true,
                branchingEnabled = race.branchingEnabled == true,
            }
        else
            caches.escortRoute = nil
        end
    else
        caches.escortRoute = nil
    end
end

---@return BJEscortArena?
local function getArena()
    return M.data
end

--- the same permission gate derby.lua uses for EditDerbyArenas, only with EditEscortArenas
---@param ctxt BJSContext
---@return boolean
local function canEdit(ctxt)
    return not ctxt.sender or
        services_permissions.hasAllPermissions(ctxt.senderID, BJ_PERMISSIONS.EditEscortArenas)
end

---@param ctxt BJSContext
---@param event string
local function refuse(ctxt, event)
    local permErr = services_lang.get("error.insufficientPermissions", ctxt.sender.lang)
    communications_tx.sendToPlayer(ctxt.senderID, "toast", "error", permErr)
    communications_tx.sendToPlayer(ctxt.senderID, event, false, permErr)
end

---@param ctxt BJSContext
---@param arena BJEscortArena
local function escortArenaSave(ctxt, arena)
    -- a malformed request (nil / non-table payload) must never reach sanitizeArena, which indexes
    -- arena.deliverySpawns directly and would throw instead of rejecting the save
    if type(arena) ~= "table" then
        if ctxt.sender then
            local typeErr = "Invalid arena data"
            communications_tx.sendToPlayer(ctxt.senderID, "toast", "error", typeErr)
            return communications_tx.sendToPlayer(ctxt.senderID, "escortArenaSaved", false, typeErr)
        end
        return
    end

    if not canEdit(ctxt) then return refuse(ctxt, "escortArenaSaved") end

    -- an emptied client mirror must not wipe a filled arena: a partial "sendCache" used to nil the
    -- client mirror, and the editor then saved that empty state (no spawns, disabled) over a working
    -- arena. When the incoming save carries no spawn at all on either side, keep the stored lists.
    local incomingDelivery = table.isArray(arena.deliverySpawns) and #arena.deliverySpawns or 0
    local incomingInterception = table.isArray(arena.interceptionSpawns)
        and #arena.interceptionSpawns or 0
    if M.data and incomingDelivery == 0 and incomingInterception == 0 then
        local storedDelivery = table.isArray(M.data.deliverySpawns) and #M.data.deliverySpawns or 0
        local storedInterception = table.isArray(M.data.interceptionSpawns)
            and #M.data.interceptionSpawns or 0
        if storedDelivery > 0 then
            arena.deliverySpawns = table.deepcopy(M.data.deliverySpawns)
        end
        if storedInterception > 0 then
            arena.interceptionSpawns = table.deepcopy(M.data.interceptionSpawns)
        end
    end

    local err = sanitizeArena(arena)
    if err then
        LogError(string.format("escortArenaSave rejected%s: %s",
            ctxt.sender and (" from " .. ctxt.sender.playerName) or "", err))
        dump(arena)
        if ctxt.sender then
            communications_tx.sendToPlayer(ctxt.senderID, "toast", "error", err)
            return communications_tx.sendToPlayer(ctxt.senderID, "escortArenaSaved", false, err)
        end
        return
    end

    M.data = arena
    saveData()

    if ctxt.sender then
        communications_tx.sendToPlayer(ctxt.senderID, "escortArenaSaved", true)
    end

    pushCacheToAll()
end

--- Legacy BeamJoy Free (BJI) arena import: BJI does not actually ship an escort mode, so there is
--- nothing meaningful to import here yet. Deliberately stubbed out for forward compatibility (a
--- future BJI fork that grows an escort mode) rather than left unimplemented: the client UI stays
--- silent when the scan finds nothing, so this costs nothing today.
local LEGACY_DIR = "scenarii"
local function scanLegacyArenas() return {} end

---@param ctxt BJSContext
local function escortLegacyImportPreview(ctxt)
    if not canEdit(ctxt) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            services_lang.get("error.insufficientPermissions", ctxt.sender.lang))
    end
    if ctxt.sender then
        communications_tx.sendToPlayer(ctxt.senderID, "escortLegacyImportPreviewResult", scanLegacyArenas())
    end
end

---@param ctxt BJSContext
local function escortLegacyImportConfirm(ctxt)
    if not canEdit(ctxt) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            services_lang.get("error.insufficientPermissions", ctxt.sender.lang))
    end
    if ctxt.sender then
        communications_tx.sendToPlayer(ctxt.senderID, "escortLegacyImportDone", 0, 0)
    end
end

local function onInit()
    communications_rx.addHandler("escortArenaSave", M.escortArenaSave)
    communications_rx.addHandler("escortLegacyImportPreview", M.escortLegacyImportPreview)
    communications_rx.addHandler("escortLegacyImportConfirm", M.escortLegacyImportConfirm)
    seedBundledEscortArena()
    loadData()
    seedEscortFromInfected()
end

M.onInit = onInit
M.onBJRequestCache = onBJRequestCache
M.onMapChanged = loadData

M.getArena = getArena
M.escortArenaSave = escortArenaSave
M.escortLegacyImportPreview = escortLegacyImportPreview
M.escortLegacyImportConfirm = escortLegacyImportConfirm

-- TODO(escort-2.0) : optional integrations deliberately left out of this port, to be finished the
-- same way services/derby.lua does them :
--   * bundledContent : ship bundledContent/activities/<map>_escort.json files so
--     seedBundledEscortArena() actually has something to seed (the seeding code + dao_bundled ledger
--     already work ; there is simply no bundled escort data yet). seedEscortFromInfected() is the
--     current stop-gap that derives an arena from bundled Infected spawns.
--   * services_props : arena.props (placed props spawned by each client during a round) is neither
--     sanitized nor persisted here yet ; derby.lua's services_props.sanitize call is the model.
--   * services_maps : escort markers/pins on the big map (derby does not have any either, but the
--     1.10.7 client drew delivery/interception/finish markers off caches.escortArena).
--   * services_crews (crew auto-join), services_lobbyInvites (KINDS.escort), services_discord
--     (round-start/finish webhooks) and the server locales are wired up through the overlay's own
--     copies of services/crews.lua, services/lobbyInvites.lua, services/discord.lua (onEscortEnd)
--     and locales/en-US.json : those files MUST be part of any build/overlay apply. Round STARTS
--     still post nothing to Discord, and the client's webhook toggle table needs an Escort entry.

return M