-- === FILE: BeamJoyServer/services/escortGrid.lua ===
--- Live Escort session state machine (lobby/countdown/escort/finished): separate from
--- services/escort.lua, which only owns the static arena *definition*, exactly mirroring the
--- hunter.lua / hunterGrid.lua split. Multiple sessions can run concurrently, same as races/hunts.
---
--- Ported to BeamJoy 2.0 (BeamJoy-Revived) against the same service APIs 2.0's derbyGrid.lua /
--- hunterGrid.lua use : services_escort.getArena(), services_vehiclePresets.getById(),
--- services_identity.getIdentityKey(), utils_async.delayTask/removeTask, services_chat.directSend,
--- services_chatCommands.addCommand, services_permissions.isStaff/hasAllPermissions,
--- communications_tx/communications_rx. The whole gameplay contract below is unchanged from 1.10.7.
---
--- РУССКОЕ РЕЗЮМЕ (для читателя):
--- Escort = командный режим "доставка vs перехват". Два режима победы, выбор через
--- defaults.winCondition :
---   - "timed" (по умолчанию, "Chase Clock") : маршрута и финиша НЕТ, арена = только спавны команд
---     + defaults. Груз (флаг isCargo) побеждает, если жив к истечению таймера раунда
---     (roundDurationSec, winReason cargoSurvived).
---   - "route" : у арены есть СВОИ точки финиша (arena.finishGates, первая точка = финиш раунда).
---     Легаси-арены без этого поля по-прежнему резолвятся через arena.finishPos либо финишный гейт
---     гонки из arena.raceId. Финиш = точка + радиус, попадание в радиус определяет КЛИЕНТ груза,
---     сервер лишь резолвит точку (session.finish). Победа доставки = delivered, либо
---     deliveredOvertime, если финиш был оспорен близким перехватчиком.
--- Общий для обоих режимов анти-камп : груз ниже minSpeed км/ч подряд speedTimeoutSec секунд →
--- детонация (speedTimeout). Эта проверка НЕ зависит от дистанции до перехватчиков — "стоять
--- можно, но недолго". Уничтожение груза — ВСЕГДА мгновенная победа перехвата (cargoDestroyed):
--- автоспавна после уничтожения нет.
--- Окно "овертайма" (overtimeStartedAt/overtimeDeadlineAt) — не правило удержания, а:
---   - "timed" : индикатор "финального рывка" — открывается только в последние
---     overtimeDurationSec секунд раунда И если перехватчик ближе overtimeDistanceM; победителя не
---     решает (исход решают анти-камп и таймер раунда).
---   - "route" : оспоренный финиш, открывается escortCargoFinishCrossed; выжил до конца окна →
---     deliveredOvertime.
--- Респаун груза = обычный reset через escortRespawnTick (ветка cargo) : свой cargoRespawnLimit +
--- cargoRespawnFreezeSec (фриз, он же грация анти-кампа через cargoRespawnGraceUntil); блок по
--- дистанции cargoRespawnBlockDistanceM проверяется на клиенте.
--- Команды разбиваются динамически на COUNTDOWN (см. assignTeams). Нечётное число игроков —
--- "лишний" игрок уходит на сторону согласно defaults.teamAssignMode (random/favorDelivery/
--- favorInterception).
--- Остальные респауны — по настройкам команды
--- (enable/delay/limit). Клиент-груз периодически (2 Гц) шлёт escortCargoUpdate(speedKmh,
--- closestInterceptorDistanceM) — это единственный источник правды о скорости и дистанции
--- сближения, сервер сам решает, когда детонировать (анти-камп) и когда открывать/сбрасывать
--- окно/индикатор овертайма.

---@alias BJEscortSessionState "LOBBY"|"COUNTDOWN"|"ESCORT"|"FINISHED"
---@alias BJEscortWinner "delivery"|"interception"

---@class BJEscortParticipant
---@field playerID integer
---@field playerName string
---@field team "delivery"|"interception"? nil in LOBBY, assigned at COUNTDOWN
---@field isCargo boolean only ever true for exactly one delivery member, picked at COUNTDOWN
---@field ready boolean
---@field spawnPos {x: number, y: number, z: number}?
---@field spawnDir {x: number, y: number, z: number}?
---@field vehicleModel string? reported at ready, same pattern as hunter/races
---@field vehicleConfirmed boolean reset false at every COUNTDOWN, set true by escortVehicleConfirmed
---@field respawnCount integer how many times this participant has crashed/reset this round ;
---non-cargo only ; used to enforce respawnLimit (client-side, mirrored here for the payload)
---@field eliminated boolean set true once the participant's respawn limit is exhausted, or (for
---the cargo) once their vehicle is destroyed/detonated. Eliminated participants stop being counted
---toward their team's "still active" tally for team-wipe detection
---@field cargoSpeedKmh number? cargo-only : last speed reported by the cargo's own client. Server
---uses this for the speed-drop detonation check (see tickCargoSpeed), falling back to 0 when the
---last update is stale
---@field cargoLastUpdateAt integer? cargo-only : GetCurrentTime() of the last escortCargoUpdate ;
---used to age out stale updates (a network hiccup or a genuinely stopped cargo both look like
---"speed 0" from the server's point of view, and both should count toward detonation)
---@field cargoClosestInterceptorDistM number? cargo-only : last reported distance to the nearest
---interceptor, updated along with cargoSpeedKmh ; -1 means "no interceptor within the client's
---knowledge". Never feeds the anti-camp rule (tickCargoSpeed ignores proximity) : it only drives
---the overtime window — the timed final-stretch indicator and route's contested finish
---@field cargoRespawnCount integer how many times the cargo has been reset this round through the
---ordinary respawn path (escortRespawnTick's cargo branch) ; destruction is NOT counted here, it
---always ends the round
---@field cargoRespawnGraceUntil integer? GetCurrentTime() until which the freshly-respawned cargo is
---frozen and exempt from the anti-camp rule (set by escortRespawnTick, read by tickCargoSpeed)

---@class BJEscortSessionSettings host-configurable at start time, seeded from BJEscortDefaults
---@field minSpeed number
---@field speedTimeoutSec number
---@field teamAssignMode "random"|"favorDelivery"|"favorInterception"
---@field cargoVehiclePresetId integer?
---@field cargoVehiclePool BJVehiclePresetEntry[]?
---@field cargoVehicleLabel string?
---@field deliveryVehiclePresetId integer?
---@field deliveryVehiclePool BJVehiclePresetEntry[]?
---@field deliveryVehicleLabel string?
---@field interceptionVehiclePresetId integer?
---@field interceptionVehiclePool BJVehiclePresetEntry[]?
---@field interceptionVehicleLabel string?
---@field deliveryRespawnEnabled boolean
---@field deliveryRespawnDelaySec number
---@field deliveryRespawnLimit integer?
---@field interceptionRespawnEnabled boolean
---@field interceptionRespawnDelaySec number
---@field interceptionRespawnLimit integer?
---@field cargoRespawnEnabled boolean
---@field cargoRespawnLimit integer?
---@field cargoRespawnFreezeSec number
---@field cargoRespawnBlockDistanceM number
---@field overtimeDistanceM number
---@field overtimeDurationSec number
---@field gridTimeout integer
---@field gridReadyTimeout integer
---@field countdown integer
---@field vehicleConfirmTimeout integer
---@field roundDurationSec number hard round-length ceiling, seconds ; starts at ESCORT. Only used
---when winCondition == "timed" (route mode leaves roundDeadlineAt nil)
---@field winCondition "timed"|"route" "timed" : the cargo wins by surviving roundDurationSec ;
---"route" : the cargo wins by reaching the resolved finish point (session.finish), whose radius is
---checked on the cargo's own client
---@field finishRadius number meters, route mode only : radius around the resolved finish point that
---counts as reached. The radius test itself runs on the cargo's client (shared by an arena finish
---gate and the legacy manual arena.finishPos) ; the server only publishes the point and this radius
---@field spawnFinishClearanceM number meters, route mode only : how far from the round's finish a
---delivery spawn has to sit to be a candidate cargo anchor (see assignSpawns). Purely a spawn
---selection heuristic, never a gameplay rule ; default 750
---@field randomizeVehiclePool boolean
---@field usePredefinedSpawns boolean when false, players keep their current position at round
---start instead of being teleported to the arena's spawn points ; default true

---@class BJEscortSession
---@field id string
---@field starterID integer
---@field joinable boolean always true, same "a solo round is meaningless" reasoning as hunter/race
---@field settings BJEscortSessionSettings
---@field state BJEscortSessionState
---@field createdAt integer
---@field allReadyAt integer?
---@field startedAt integer?
---@field winner BJEscortWinner? set once state reaches FINISHED via a real win (not a cancel)
---@field winReason string? machine-readable reason for the win, set alongside winner at
---endEscort. One of : "cargoSurvived" (timed only), "cargoDestroyed", "speedTimeout", "cargoLeft",
---"delivered" / "deliveredOvertime" (route only), "deliveryWipedOut", "interceptionWipedOut"
---(plus "debug" from the staff /escort debug finish command). Clients display it through the
---locale-backed reason keys
---@field finish {pos:{x:number,y:number,z:number}, radius:number}? route-mode finish, resolved once at
---escortStart from the arena's own finishGates (first gate), else the legacy arena.finishPos, else
---the legacy arena race's finish gate. Pure
---description of WHERE the finish is and how wide : the actual radius detection runs on the cargo's
---own client, which then reports escortCargoFinishCrossed. nil in timed mode
---@field roundDeadlineAt integer? startedAt + roundDurationSec ; the round-length ceiling, set at
---ESCORT entry in timed mode only (nil in route mode, where the resolved finish point decides). With
---the cargo still alive when it elapses, delivery wins (see tickRoundTimer)
---@field participants tablelib<integer, BJEscortParticipant> index playerID
---@field arenaSnapshot BJEscortArena resolved once at session-build time
---@field cargoPlayerID integer? the ONE participant flagged as cargo, assigned at COUNTDOWN
---@field countdownTicking boolean false until every participant confirms a matching vehicle
---@field countdownStartedAt number? server time when the visible countdown starts
---@field overtimeStartedAt integer? start of the current overtime window, mode-specific (see
---tickCargoSpeed / escortCargoFinishCrossed). "timed" : set while the closest reported interceptor
---is within overtimeDistanceM AND at most overtimeDurationSec remains on the round clock — a HUD
---tension signal only, the anti-camp rule decides that mode. "route" : set by
---escortCargoFinishCrossed for a contested finish. nil = no window open
---@field overtimeDeadlineAt integer? overtimeStartedAt + settings.overtimeDurationSec. "timed" : on
---expiry the indicator just clears and can re-arm (tickOvertime). "route" : on expiry delivery wins
---with deliveredOvertime
---@field _speedDropSince integer? private : GetCurrentTime() of the first tick where the cargo was
---under minSpeed, nil while it is fast enough. Proximity-INDEPENDENT (the anti-camp "stand still"
---rule applies whether or not an interceptor is nearby)
---@field debugSolo boolean? staff-only bypass, same as hunterGrid's own (see "/escort debug" cmds)

local M = {
    dependencies = { "services_escort", "services_vehiclePresets",
        "utils_async", "services_identity", "services_races" },

    ---@type tablelib<string, BJEscortSession>
    sessions = Table(),

    ---@type tablelib<integer, string> playerID -> sessionId
    spectators = Table(),
}

-- matches Hunter's own floor (a "round" with 1 player total is meaningless) : with 2 the split
-- becomes 1 delivery (cargo alone, no escort) vs 1 interception, which the mission still works as
local MINIMUM_PARTICIPANTS = 2

---@param playerID integer
---@return BJEscortSession?
local function findSessionByParticipant(playerID)
    return M.sessions:find(function(s) return s.participants[playerID] ~= nil end)
end

---@param session BJEscortSession
---@param playerID integer
---@param playerName string
local function addParticipant(session, playerID, playerName)
    session.participants[playerID] = {
        playerID = playerID,
        playerName = playerName,
        ready = false,
        vehicleConfirmed = false,
        respawnCount = 0,
        cargoRespawnCount = 0,
        cargoRespawnGraceUntil = nil,
        eliminated = false,
        isCargo = false,
    }
end

--- Assigns real team memberships at COUNTDOWN time. Picks deliverySize as half the roster plus
--- (on an odd roster) one extra seat assigned per settings.teamAssignMode, then picks a uniformly
--- random delivery member as the cargo. The ONE place participant.team/isCargo get written,
--- mirroring hunterGrid's assignRoles.
---@param session BJEscortSession
local function assignTeams(session)
    local ids = session.participants:keys()
    local n = #ids
    local extra = n % 2
    local extraToDelivery
    if extra == 0 then
        extraToDelivery = 0
    elseif session.settings.teamAssignMode == "favorDelivery" then
        extraToDelivery = 1
    elseif session.settings.teamAssignMode == "favorInterception" then
        extraToDelivery = 0
    else -- "random"
        extraToDelivery = math.random(0, 1)
    end
    local deliverySize = math.floor(n / 2) + extraToDelivery
    if n == 1 then
        -- solo round (staff "/escort debug start") : the lone player has to be the cargo, otherwise
        -- the session would open with an empty delivery team and no objective at all
        deliverySize = 1
    end

    -- shuffled copy of ids, so team pick is not biased by pairs() iteration order
    local shuffled = {}
    for _, id in ipairs(ids) do table.insert(shuffled, id) end
    for i = #shuffled, 2, -1 do
        local j = math.random(i)
        shuffled[i], shuffled[j] = shuffled[j], shuffled[i]
    end

    session.cargoPlayerID = nil
    session.participants:forEach(function(p)
        p.team = nil
        p.isCargo = false
    end)
    for i, id in ipairs(shuffled) do
        session.participants[id].team = i <= deliverySize and "delivery" or "interception"
    end
    -- cargo: random pick among delivery members
    local deliveryIds = table.filter(shuffled, function(id)
        return session.participants[id].team == "delivery"
    end)
    if #deliveryIds > 0 then
        local pick = deliveryIds[math.random(#deliveryIds)]
        session.cargoPlayerID = pick
        session.participants[pick].isCargo = true
    end
end

-- route mode : a delivery spawn closer than the session's spawnFinishClearanceM to the round's finish
-- is never picked as the cargo's anchor when at least one delivery spawn sits outside it. A plain
-- "farthest spawn" pick alone could still leave an arena whose whole delivery side is parked next to
-- the finish line ; this clearance is what makes the round a real drive. Purely a spawn-selection
-- heuristic, not gameplay : if EVERY delivery spawn is inside it, the farthest one still wins (never a
-- spawnless round). The distance itself is host-configurable (settings.spawnFinishClearanceM, default
-- 750 m, arena default carried by escort.lua's sanitizeArena).
---@param settings BJEscortSessionSettings?
---@return number
local function finishClearanceM(settings)
    local v = settings and settings.spawnFinishClearanceM
    return math.max(0, tonumber(v) or 750)
end

--- squared distance between two points, used only for spawn-anchor ranking (no sqrt needed)
---@param a {x:number,y:number,z:number}
---@param b {x:number,y:number,z:number}
---@return number
local function distanceSquared(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
    return dx * dx + dy * dy + dz * dz
end

--- Assigns each participant a real spawn point from their team's own list. The delivery spawn that
--- becomes the anchor is picked AT RANDOM among the delivery spawns that sit outside the session's
--- spawnFinishClearanceM from the round's finish in route mode, so the cargo and its escorts start far
--- from the finish line but not always in the same corner of the map ; if none is that far out, the
--- farthest one wins. Timed arenas (no finish) keep the original uniform random anchor. Each team's
--- spawns are then sorted nearest-first around that anchor, so both teams spawn as tight groups
--- instead of being scattered across every corner of the map. The cargo is guaranteed that anchor
--- slot : it is assigned before everyone else, so the delivery escorts land right next to it and the
--- interceptors take the nearest interception slots (a bit further out, in their own zone). Slots
--- stay deduplicated (never two players on the same spawn) and, once the pool is exhausted, the
--- remaining players are spread round-robin over it instead of all being stacked on the first slot.
---@param session BJEscortSession
local function assignSpawns(session)
    local arena = session.arenaSnapshot
    if not table.isArray(arena.deliverySpawns) or #arena.deliverySpawns == 0 then return end

    -- the anchor: both teams cluster around it, so everyone starts near where the cargo will be.
    -- Route mode aims it at a delivery spawn outside the configured finish clearance, picked at
    -- random so a fixed arena does not always start from the same corner ; without a finish there is
    -- no "far from" to aim at, so it stays a plain uniform random pick.
    local anchor
    local finishPos = session.finish and session.finish.pos
    local clearance = finishClearanceM(session.settings)
    local clearance2 = finishPos and (clearance * clearance) or nil
    if finishPos then
        local far = {}
        local farthest, farthestD = nil, -1
        for _, s in ipairs(arena.deliverySpawns) do
            if type(s.pos) == "table" then
                local d = distanceSquared(s.pos, finishPos)
                if d > farthestD then farthest, farthestD = s, d end
                if d >= clearance2 then far[#far + 1] = s end
            end
        end
        -- random among the far ones ; fall back to the single farthest spawn when the whole
        -- delivery side sits inside the clearance (a round must still have a spawn)
        local best
        if #far > 0 then
            best = far[math.random(#far)]
        else
            best = farthest
        end
        anchor = best and best.pos or nil
    else
        local s = arena.deliverySpawns[math.random(#arena.deliverySpawns)]
        anchor = s and s.pos or nil
    end
    if not anchor then return end

    -- sort a spawn list by distance to the anchor (the slot the cargo will take) so nearby slots come
    -- first. `avoidFinish` (delivery only, route mode) additionally groups the slots that sit outside
    -- the finish clearance ahead of the ones inside it : escorts therefore fill the far slots before a
    -- near-finish slot is ever used, while the assignment inside each group stays nearest-first
    ---@param pool BJEscortSpawn[]
    ---@param avoidFinish boolean?
    local function clusterPool(pool, avoidFinish)
        if #pool < 2 then return pool end
        local sorted = {}
        for _, s in ipairs(pool) do table.insert(sorted, s) end
        table.sort(sorted, function(a, b)
            if avoidFinish and finishPos then
                local aFar = distanceSquared(a.pos, finishPos) >= clearance2
                local bFar = distanceSquared(b.pos, finishPos) >= clearance2
                if aFar ~= bFar then return aFar end
            end
            local da = (a.pos.x - anchor.x) ^ 2 + (a.pos.y - anchor.y) ^ 2 + (a.pos.z - anchor.z) ^ 2
            local db = (b.pos.x - anchor.x) ^ 2 + (b.pos.y - anchor.y) ^ 2 + (b.pos.z - anchor.z) ^ 2
            return da < db
        end)
        return sorted
    end

    local deliveryPool = clusterPool(arena.deliverySpawns, true)
    local interceptionPool = clusterPool(arena.interceptionSpawns)
    local usedDelivery, usedInterception = {}, {}
    -- round-robin cursors, one per team, for the "pool exhausted" fallback
    local fallbackCursor = { delivery = 0, interception = 0 }

    local function assign(p)
        local pool, used, teamKey
        if p.team == "delivery" then
            pool, used, teamKey = deliveryPool, usedDelivery, "delivery"
        else
            pool, used, teamKey = interceptionPool, usedInterception, "interception"
        end
        local pick
        -- the cargo takes the first (anchor) slot of the delivery pool
        if p.isCargo and #pool > 0 and not used[1] then
            pick = { index = 1, slot = pool[1] }
        end
        if not pick then
            -- first still-free spawn in clustered (nearest-first) order
            for i, s in ipairs(pool) do
                if not used[i] then
                    pick = { index = i, slot = s }
                    break
                end
            end
        end
        if not pick and #pool > 0 then
            -- pool exhausted : rotate through the slots so players are not all stacked on one point
            fallbackCursor[teamKey] = (fallbackCursor[teamKey] % #pool) + 1
            pick = { index = fallbackCursor[teamKey], slot = pool[fallbackCursor[teamKey]] }
        end
        if pick then
            used[pick.index] = true
            p.spawnPos, p.spawnDir = pick.slot.pos, pick.slot.dir
        end
    end

    -- cargo first, so it is guaranteed the anchor slot, then everyone else nearest-free
    local cargo = session.cargoPlayerID and session.participants[session.cargoPlayerID]
    if cargo then assign(cargo) end
    session.participants:forEach(function(p)
        if p ~= cargo then assign(p) end
    end)
end

--- see raceGrid.lua's own resolveDisplayName for the full "why"
---@param playerID integer
---@param fallbackName string
---@return string
local function resolveDisplayName(playerID, fallbackName)
    return services_identity.getIdentityKey(playerID) or fallbackName
end

---@param session BJEscortSession
---@return table
local function summarize(session)
    local starter = session.participants[session.starterID]
    local arena = session.arenaSnapshot
    return {
        id = session.id,
        starterName = starter and resolveDisplayName(starter.playerID, starter.playerName) or "?",
        joinable = session.joinable,
        participantCount = session.participants:length(),
        maxParticipants = #arena.deliverySpawns + #arena.interceptionSpawns,
        state = session.state,
    }
end

---@param session BJEscortSession
---@return table
local function buildBasePayload(session)
    local payload = table.clone(session)
    -- server-private bookkeeping: never ship the anti-camp start timestamp to clients
    payload._speedDropSince = nil
    payload.participants = table.map(session.participants:values(), function(p)
        local c = table.clone(p)
        c.displayName = resolveDisplayName(p.playerID, p.playerName)
        return c
    end)
    if session.state == "ESCORT" and session.startedAt then
        payload.escortElapsedMs = math.floor((GetCurrentTime() - session.startedAt) * 1000)
    end
    if session.state == "COUNTDOWN" and session.countdownStartedAt then
        payload.countdownSecondsLeft = math.max(0,
            math.ceil(session.settings.countdown - (GetCurrentTime() - session.countdownStartedAt)))
    end
    -- duplicated at the top level for convenience: the cloned settings already carry it, but the HUD
    -- reads a flat payload
    payload.winCondition = session.settings.winCondition
    -- remaining seconds of the current overtime window. "timed" : the proximity indicator (nil while
    -- no interceptor is within overtimeDistanceM). "route" : the contested-finish window opened by
    -- escortCargoFinishCrossed, counting down to deliveredOvertime.
    if session.state == "ESCORT" and session.overtimeDeadlineAt then
        payload.overtimeSecondsLeft = math.max(0, math.ceil(session.overtimeDeadlineAt - GetCurrentTime()))
    end
    -- round-length countdown (timed mode only : route leaves roundDeadlineAt nil, so this key is
    -- simply absent there). Always exposed while in ESCORT in timed mode, regardless of the
    -- overtime window : the two clocks run in parallel.
    -- Spectators get the very same payload (buildBasePayload feeds escortSpectateUpdate too), so
    -- both the participant HUD and the spectator HUD read one authoritative number.
    if session.state == "ESCORT" and session.roundDeadlineAt then
        payload.roundSecondsLeft = math.max(0, math.ceil(session.roundDeadlineAt - GetCurrentTime()))
    end
    if session.state == "LOBBY" and session.joinable then
        payload.gridReadySecondsLeft = session.allReadyAt and
            math.max(0, math.ceil(session.settings.gridReadyTimeout - (GetCurrentTime() - session.allReadyAt)))
            or nil
        payload.gridTimeoutSecondsLeft = math.max(0,
            math.ceil(session.settings.gridTimeout - (GetCurrentTime() - session.createdAt)))
    end
    return payload
end

---@param session BJEscortSession
local function pushSessionUpdate(session)
    local base = buildBasePayload(session)
    session.participants:forEach(function(_, playerID)
        communications_tx.sendToPlayer(playerID, "escortSessionUpdate", base)
    end)
    M.spectators:forEach(function(sessionId, playerID)
        if sessionId == session.id then
            communications_tx.sendToPlayer(playerID, "escortSpectateUpdate", base)
        end
    end)
end

local function pushOpenSessionsList()
    local visible = M.sessions:filter(function(s)
        return (s.state == "LOBBY" and s.joinable) or s.state == "COUNTDOWN" or s.state == "ESCORT"
    end):map(summarize):values()
    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "escortSessionsList", visible)
end

---@param session BJEscortSession
local function removeSession(session)
    if services_escortLeaderboard and services_escortLeaderboard.discardMatch then
        services_escortLeaderboard.discardMatch(session.id)
    end
    utils_async.removeTask("BJEscortGrid-" .. session.id .. "-readyTimeout")
    utils_async.removeTask("BJEscortGrid-" .. session.id .. "-gridTimeout")
    utils_async.removeTask("BJEscortGrid-" .. session.id .. "-vehicleConfirm")
    utils_async.removeTask("BJEscortGrid-" .. session.id .. "-countdown")
    utils_async.removeTask("BJEscortGrid-" .. session.id .. "-cleanup")
    session.participants:forEach(function(_, playerID)
        communications_tx.sendToPlayer(playerID, "escortSessionRemoved", session.id)
    end)
    M.spectators:forEach(function(sessionId, playerID)
        if sessionId == session.id then
            communications_tx.sendToPlayer(playerID, "escortSpectateRemoved", session.id)
            M.spectators[playerID] = nil
        end
    end)
    M.sessions[session.id] = nil
    pushOpenSessionsList()
end

--- Posts a real win to Discord (services/discord.lua's onEscortEnd), the same optional webhook
--- services/derbyGrid.lua's endGame fires : a staff-only solo test round never posts, and a cancel
--- (removeSession, never a win) has no winner to report
---@param session BJEscortSession
local function notifyDiscordEnd(session)
    if session.debugSolo then return end
    if not (services_discord and services_discord.onEscortEnd) then return end
    local delivery, interception, cargo = {}, {}, nil
    session.participants:forEach(function(p)
        local name = resolveDisplayName(p.playerID, p.playerName)
        if p.team == "delivery" then
            delivery[#delivery + 1] = name
        elseif p.team == "interception" then
            interception[#interception + 1] = name
        end
        if p.isCargo then cargo = name end
    end)
    pcall(services_discord.onEscortEnd, {
        winner = session.winner,
        winReason = session.winReason,
        winCondition = session.settings.winCondition,
        cargo = cargo,
        delivery = delivery,
        interception = interception,
        players = session.participants:length(),
        durationSec = session.startedAt and
            math.max(0, math.floor(GetCurrentTime() - session.startedAt)) or nil,
    })
end

--- a real win, as opposed to escortCancel, which tears the session down immediately with no
--- FINISHED/results step at all
---@param session BJEscortSession
---@param winner BJEscortWinner
---@param winReason string? machine-readable reason, stored next to winner and shipped to every
---participant/spectator so the UI can explain *why* the round ended (see BJEscortSession.winReason)
local function endEscort(session, winner, winReason)
    if session.state == "FINISHED" then return end
    session.state = "FINISHED"
    session.winner = winner
    session.winReason = winReason
    -- Persist only the server's immutable normal-round result; the stats service filters debug,
    -- cancelled/pre-start and non-final teardown paths.
    if services_escortLeaderboard and services_escortLeaderboard.recordFinishedMatch then
        local saved, err = pcall(services_escortLeaderboard.recordFinishedMatch, session)
        if not saved then LogError("escort leaderboard: " .. tostring(err)) end
    end
    session.overtimeStartedAt = nil
    session.overtimeDeadlineAt = nil
    -- detonation visual : pushed only for the reasons that actually blow the cargo up (a plain
    -- cargoLeft / deliveryWipedOut must not fake an explosion), to every participant AND to the
    -- spectators so nobody's HUD disagrees about what happened. Doesn't affect state: winner is
    -- already decided by the time this fires.
    if winReason == "speedTimeout" or winReason == "cargoDestroyed" then
        session.participants:forEach(function(_, playerID)
            communications_tx.sendToPlayer(playerID, "escortCargoDetonated",
                session.cargoPlayerID)
        end)
        M.spectators:forEach(function(sessionId, playerID)
            if sessionId == session.id then
                communications_tx.sendToPlayer(playerID, "escortCargoDetonated",
                    session.cargoPlayerID)
            end
        end)
    end
    pushSessionUpdate(session)
    notifyDiscordEnd(session)
    utils_async.delayTask(function() removeSession(session) end,
        10, "BJEscortGrid-" .. session.id .. "-cleanup")
end

--- Resolves the arena's referenced race (arena.raceId) into the plain route descriptor the session
--- carries: the label and the gate list, which are informational (client preview / UI naming) — route
--- mode has no gate-by-gate progression, only the single finish point resolved by resolveFinish. Gates
--- are deep-copied so a live session never aliases the editable race definition. nil when the arena
--- has no raceId or when the race is gone (race deleted / arena imported from another map's data).
---@param arena BJEscortArena
---@return {name: string, gates BJRaceGate[], loopable: boolean, branchingEnabled: boolean}?
local function resolveRoute(arena)
    if not arena.raceId then return nil end
    local race = services_races.getById(arena.raceId)
    if not race then return nil end
    return {
        name = race.name,
        gates = table.deepcopy(race.gates),
        loopable = race.loopable == true,
        branchingEnabled = race.branchingEnabled == true,
    }
end

--- Resolves the finish for route mode into a single point+radius. The arena's own finishGates list
--- wins ; the FIRST gate is the round's finish (a list models "the authored finish points of this
--- arena", and taking the first keeps it deterministic : the admin always knows where a round ends).
--- Legacy fallbacks, in order : a manual arena.finishPos, then the referenced race's finish gate
--- (last gate, or the isFinish one on branching routes). The reference race is only used to pick
--- that one point — it is not a chain of checkpoints. The result is published to the clients as
--- session.finish ; the actual "is the cargo inside the radius" test runs on the cargo's own client
--- (escortCargoFinishCrossed), not here.
--- Returns nil when none is available (route mode can't run).
---@param arena BJEscortArena
---@param settings BJEscortSessionSettings? resolved session settings : their finishRadius already
---carries the start-time override, so it has to win over the arena default
---@return {pos:{x:number,y:number,z:number}, radius:number}?
local function resolveFinish(arena, settings)
    local radius = (settings and settings.finishRadius) or
        (arena.defaults and arena.defaults.finishRadius) or 30
    if table.isArray(arena.finishGates) then
        for _, gate in ipairs(arena.finishGates) do
            if type(gate) == "table" and type(gate.pos) == "table" then
                return {
                    pos = { x = gate.pos.x, y = gate.pos.y, z = gate.pos.z },
                    radius = radius,
                }
            end
        end
    end
    if arena.finishPos then
        return { pos = { x = arena.finishPos.x, y = arena.finishPos.y, z = arena.finishPos.z }, radius = radius }
    end
    local route = resolveRoute(arena)
    if route and route.gates and #route.gates > 0 then
        local gate
        if route.branchingEnabled then
            for _, g in ipairs(route.gates) do
                if g.isFinish then gate = g; break end
            end
        end
        gate = gate or route.gates[#route.gates]
        if gate then
            return { pos = { x = gate.pos.x, y = gate.pos.y, z = gate.pos.z }, radius = radius }
        end
    end
    return nil
end

---@param arena BJEscortArena
---@param overrides table?
---@return BJEscortSessionSettings
local function buildSettings(arena, overrides)
    overrides = overrides or {}
    local defaults = arena.defaults or {}

    local function resolvePool(overrideKey, defaultsKey)
        local presetId = tonumber(overrides[overrideKey]) or defaults[defaultsKey]
        if not presetId then return nil, nil, nil end
        local preset = services_vehiclePresets.getById(presetId)
        if preset and table.isArray(preset.entries) and #preset.entries > 0 then
            return presetId, preset.entries, preset.name
        end
        return nil, nil, nil
    end

    local cargoId, cargoPool, cargoLabel = resolvePool("cargoVehiclePresetId", "cargoVehiclePresetId")
    local deliveryId, deliveryPool, deliveryLabel =
        resolvePool("deliveryVehiclePresetId", "deliveryVehiclePresetId")
    local interceptionId, interceptionPool, interceptionLabel =
        resolvePool("interceptionVehiclePresetId", "interceptionVehiclePresetId")

    -- teamAssignMode must be a real, valid enum value at every fallback step, same
    -- "must check every valid value" reasoning as hunterGrid's own hunterRespawnStrategy
    local teamAssignMode = overrides.teamAssignMode
    if teamAssignMode ~= "random" and teamAssignMode ~= "favorDelivery" and
        teamAssignMode ~= "favorInterception" then
        teamAssignMode = defaults.teamAssignMode
    end
    if teamAssignMode ~= "random" and teamAssignMode ~= "favorDelivery" and
        teamAssignMode ~= "favorInterception" then
        teamAssignMode = "random"
    end

    -- winCondition: same override->default->fallback chain, both valid values checked at each step
    local winCondition = overrides.winCondition
    if winCondition ~= "timed" and winCondition ~= "route" then
        winCondition = defaults.winCondition
    end
    if winCondition ~= "timed" and winCondition ~= "route" then
        winCondition = "timed"
    end

    local function bool(overrideKey, defaultsKey, defaultVal)
        if overrides[overrideKey] ~= nil then return overrides[overrideKey] == true end
        if defaults[defaultsKey] ~= nil then return defaults[defaultsKey] == true end
        return defaultVal
    end

    local function num(overrideKey, defaultsKey, defaultVal, minVal, maxVal)
        local v = tonumber(overrides[overrideKey]) or defaults[defaultsKey] or defaultVal
        if minVal ~= nil then v = math.max(minVal, v) end
        if maxVal ~= nil then v = math.min(maxVal, v) end
        return v
    end

    local deliveryRespawnLimit = overrides.deliveryRespawnLimit
    if deliveryRespawnLimit == nil then deliveryRespawnLimit = defaults.deliveryRespawnLimit end
    if deliveryRespawnLimit ~= nil then
        deliveryRespawnLimit = math.max(0, math.floor(tonumber(deliveryRespawnLimit) or 0))
    end
    local interceptionRespawnLimit = overrides.interceptionRespawnLimit
    if interceptionRespawnLimit == nil then interceptionRespawnLimit = defaults.interceptionRespawnLimit end
    if interceptionRespawnLimit ~= nil then
        interceptionRespawnLimit = math.max(0, math.floor(tonumber(interceptionRespawnLimit) or 0))
    end

    local cargoRespawnLimit = overrides.cargoRespawnLimit
    if cargoRespawnLimit == nil then cargoRespawnLimit = defaults.cargoRespawnLimit end
    if cargoRespawnLimit == nil then cargoRespawnLimit = 1 end
    if cargoRespawnLimit ~= nil then
        cargoRespawnLimit = math.max(0, math.floor(tonumber(cargoRespawnLimit) or 0))
    end

    return {
        minSpeed = num("minSpeed", "minSpeed", 30, 1),
        speedTimeoutSec = num("speedTimeoutSec", "speedTimeoutSec", 5, 1),
        teamAssignMode = teamAssignMode,
        winCondition = winCondition,
        cargoVehiclePresetId = cargoId,
        cargoVehiclePool = cargoPool,
        cargoVehicleLabel = cargoLabel,
        deliveryVehiclePresetId = deliveryId,
        deliveryVehiclePool = deliveryPool,
        deliveryVehicleLabel = deliveryLabel,
        interceptionVehiclePresetId = interceptionId,
        interceptionVehiclePool = interceptionPool,
        interceptionVehicleLabel = interceptionLabel,
        deliveryRespawnEnabled = bool("deliveryRespawnEnabled", "deliveryRespawnEnabled", true),
        deliveryRespawnDelaySec = num("deliveryRespawnDelaySec", "deliveryRespawnDelaySec", 10, 0),
        deliveryRespawnLimit = deliveryRespawnLimit,
        interceptionRespawnEnabled = bool("interceptionRespawnEnabled", "interceptionRespawnEnabled", true),
        interceptionRespawnDelaySec = num("interceptionRespawnDelaySec", "interceptionRespawnDelaySec", 10, 0),
        interceptionRespawnLimit = interceptionRespawnLimit,
        cargoRespawnEnabled = bool("cargoRespawnEnabled", "cargoRespawnEnabled", false),
        cargoRespawnLimit = cargoRespawnLimit,
        cargoRespawnFreezeSec = num("cargoRespawnFreezeSec", "cargoRespawnFreezeSec", 10, 0),
        cargoRespawnBlockDistanceM = num("cargoRespawnBlockDistanceM", "cargoRespawnBlockDistanceM", 150, 0),
        overtimeDistanceM = num("overtimeDistanceM", "overtimeDistanceM", 200, 0),
        overtimeDurationSec = num("overtimeDurationSec", "overtimeDurationSec", 30, 1),
        gridTimeout = num("gridTimeout", "gridTimeout", 180, 10),
        gridReadyTimeout = num("gridReadyTimeout", "gridReadyTimeout", 10, 0),
        countdown = num("countdown", "countdown", 10, 0, 600),
        vehicleConfirmTimeout = num("vehicleConfirmTimeout", "vehicleConfirmTimeout", 20, 3),
        roundDurationSec = num("roundDurationSec", "roundDurationSec", 600, 60, 1800),
        finishRadius = num("finishRadius", "finishRadius", 30, 5, 200),
        spawnFinishClearanceM = num("spawnFinishClearanceM", "spawnFinishClearanceM", 750, 0),
        randomizeVehiclePool = bool("randomizeVehiclePool", "randomizeVehiclePool", false),
        usePredefinedSpawns = bool("usePredefinedSpawns", "usePredefinedSpawns", true),
    }
end

---@param session BJEscortSession
local function beginCountdown(session)
    session.state = "COUNTDOWN"
    assignTeams(session)
    if session.settings.usePredefinedSpawns then
        assignSpawns(session)
    end
    session.countdownTicking = false
    session.participants:forEach(function(p) p.vehicleConfirmed = false end)
    utils_async.delayTask(function() M.onVehicleConfirmTimeout(session.id) end,
        session.settings.vehicleConfirmTimeout, "BJEscortGrid-" .. session.id .. "-vehicleConfirm")
    pushSessionUpdate(session)
    pushOpenSessionsList()
end

local function hasActiveInterception(session)
    return session.participants:find(function(p)
        return p.team == "interception" and not p.eliminated
    end) ~= nil
end

---@param sessionId string
local function beginEscort(sessionId)
    local session = M.sessions[sessionId]
    if not session or session.state ~= "COUNTDOWN" then return end
    -- never start a round whose delivery side has no cargo: tear the session down instead of
    -- leaving an objective-less "delivery" team running (assignTeams always sets one; this guards
    -- against a debug/team edit that wiped it)
    if not session.cargoPlayerID or not session.participants[session.cargoPlayerID] then
        return removeSession(session)
    end
    if not session.debugSolo and not hasActiveInterception(session) then
        return endEscort(session, "delivery", "interceptionWipedOut")
    end
    session.state = "ESCORT"
    session.startedAt = GetCurrentTime()
    -- round-length timer exists in timed mode only: route mode is decided by the resolved finish
    -- point (detected on the cargo's client), so a nil deadline keeps tickRoundTimer (and
    -- roundSecondsLeft in the payload) out of the round
    if session.settings.winCondition == "timed" then
        session.roundDeadlineAt = GetCurrentTime() + session.settings.roundDurationSec
    else
        session.roundDeadlineAt = nil
    end
    session.overtimeStartedAt = nil
    session.overtimeDeadlineAt = nil
    session._speedDropSince = nil
    if services_escortLeaderboard and services_escortLeaderboard.captureMatchParticipant then
        session.participants:forEach(function(p)
            services_escortLeaderboard.captureMatchParticipant(session.id, p)
        end)
    end
    session.participants:forEach(function(p)
        p.respawnCount = 0
        p.cargoRespawnCount = 0
        p.cargoRespawnGraceUntil = nil
        p.eliminated = false
        p.cargoSpeedKmh = nil
        p.cargoLastUpdateAt = nil
        p.cargoClosestInterceptorDistM = nil
    end)
    pushSessionUpdate(session)
end

-- Forward-declared: both the vehicle-confirm timeout below and checkAllVehiclesConfirmed reference
-- it before its actual definition. The declaration MUST precede those two functions. If it comes
-- after them (as it used to), their references compile to a GLOBAL lookup instead of this local,
-- the global stays nil because the later `function startCountdownTimer` assigns the local of the
-- same name, and the countdown therefore never started once every vehicle was confirmed
-- ("attempt to call a nil value (global 'startCountdownTimer')").
local startCountdownTimer

---@param sessionId string
local function onVehicleConfirmTimeout(sessionId)
    local session = M.sessions[sessionId]
    if not session or session.state ~= "COUNTDOWN" or session.countdownTicking then return end
    startCountdownTimer(session)
    pushSessionUpdate(session)
end

---@param session BJEscortSession
local function checkAllVehiclesConfirmed(session)
    if session.state ~= "COUNTDOWN" or session.countdownTicking then return end
    if session.participants:every(function(p) return p.vehicleConfirmed end) then
        startCountdownTimer(session)
    end
end

-- 2.0 port fix : 1.10.7 wrote `function startCountdownTimer(session)`, which assigns a GLOBAL
-- (same class of bug the comment above describes) instead of the forward-declared local. It is
-- assigned to the local below so onVehicleConfirmTimeout / checkAllVehiclesConfirmed resolve it.
---@param session BJEscortSession
startCountdownTimer = function(session)
    if session.countdownTicking then return end
    session.countdownTicking = true
    session.countdownStartedAt = GetCurrentTime()
    utils_async.removeTask("BJEscortGrid-" .. session.id .. "-vehicleConfirm")
    utils_async.delayTask(function() beginEscort(session.id) end,
        session.settings.countdown, "BJEscortGrid-" .. session.id .. "-countdown")
end

-- forward-declared for updateAllReadyState
local tryStartFromLobby

---@param session BJEscortSession
local function updateAllReadyState(session)
    local allReady = session.participants:length() > 0 and
        session.participants:every(function(p) return p.ready end)
    local key = "BJEscortGrid-" .. session.id .. "-readyTimeout"
    if allReady and not session.allReadyAt then
        session.allReadyAt = GetCurrentTime()
        utils_async.delayTask(function() tryStartFromLobby(session) end,
            session.settings.gridReadyTimeout, key)
    elseif not allReady and session.allReadyAt then
        session.allReadyAt = nil
        utils_async.removeTask(key)
    end
end

---@param session BJEscortSession
tryStartFromLobby = function(session)
    if session.state ~= "LOBBY" then return end
    if session.participants:length() < MINIMUM_PARTICIPANTS and not session.debugSolo then return end
    if not session.participants:every(function(p) return p.ready end) then return end
    updateAllReadyState(session)
    if not session.debugSolo and
        not (session.allReadyAt and GetCurrentTime() - session.allReadyAt >= session.settings.gridReadyTimeout) then
        return
    end
    beginCountdown(session)
end

---@param sessionId string
local function onGridTimeout(sessionId)
    local session = M.sessions[sessionId]
    if not session or session.state ~= "LOBBY" then return end
    local kicked = session.participants:filter(function(p) return not p.ready end):values()
    session.participants = session.participants:filter(function(p) return p.ready end)
    table.forEach(kicked, function(p)
        communications_tx.sendToPlayer(p.playerID, "escortSessionRemoved", session.id)
    end)
    if session.participants:length() < MINIMUM_PARTICIPANTS and not session.debugSolo then
        return removeSession(session)
    end
    beginCountdown(session)
end

---@param ctxt BJSContext
---@param opts table?
local function escortStart(ctxt, opts)
    if not ctxt.sender then return end
    -- starting a session ends any spectating this player was doing, otherwise the client would
    -- keep receiving escortSpectateUpdate for the old session next to its new session payload
    local spectateId = M.spectators[ctxt.senderID]
    if spectateId then
        M.spectators[ctxt.senderID] = nil
        communications_tx.sendToPlayer(ctxt.senderID, "escortSpectateRemoved", spectateId)
    end
    if findSessionByParticipant(ctxt.senderID) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            services_lang.get("error.escort.alreadyInSession", ctxt.sender.lang))
    end
    if services_footballGrid and services_footballGrid.findSessionByParticipant(ctxt.senderID) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "Leave your Football session before entering Escort")
    end
    local arena = services_escort.getArena()
    if not arena or not arena.enabled then return end

    opts = opts or {}
    local settings = buildSettings(arena, opts)
    -- route mode needs a resolvable finish (arena finish gate, legacy manual point or legacy race
    -- finish gate): refuse to open a session that could never be finished. Route mode also starts
    -- delivery on the race's own start grid when the referenced race has one.
    local finish = nil
    local routeDeliverySpawns = nil
    if settings.winCondition == "route" then
        finish = resolveFinish(arena, settings)
        if not finish then
            communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
                "Enabling route mode requires a finish gate, a finish point or a valid race")
            return
        end
        local race = arena.raceId and services_races.getById(arena.raceId)
        if race and table.isArray(race.startPositions) and #race.startPositions > 0 then
            routeDeliverySpawns = table.deepcopy(race.startPositions)
        end
    end

    ---@type BJEscortSession
    local session = {
        id = UUID(),
        starterID = ctxt.senderID,
        joinable = true,
        settings = settings,
        state = "LOBBY",
        createdAt = ctxt.time,
        participants = Table(),
        arenaSnapshot = table.deepcopy(arena),
        finish = finish,
        countdownTicking = false,
        debugSolo = opts.debugSolo == true and services_permissions.isStaff(ctxt.sender.playerName),
    }
    if routeDeliverySpawns then
        -- route mode: delivery (cargo + escorts) starts together on the race's own start grid,
        -- interceptors keep the arena's interception spawns (seeded from infected)
        session.arenaSnapshot.deliverySpawns = routeDeliverySpawns
    end
    addParticipant(session, ctxt.senderID, ctxt.sender.playerName)
    M.sessions[session.id] = session

    utils_async.delayTask(function() onGridTimeout(session.id) end,
        session.settings.gridTimeout, "BJEscortGrid-" .. session.id .. "-gridTimeout")

    pushSessionUpdate(session)
    pushOpenSessionsList()
    -- every free crewmate of the starter rides along, through the same escortJoin entry point the
    -- UI/chat use (which re-checks state, joinability and the arena cap), exactly like derbyStart
    services_crews.pullIn(ctxt.senderID, "escort", session.id)
    return session.id
end

---@param ctxt BJSContext
---@param sessionId string
local function escortJoin(ctxt, sessionId)
    if not ctxt.sender then return end
    -- joining ends any spectating this player was doing (same reasoning as escortStart)
    local spectateId = M.spectators[ctxt.senderID]
    if spectateId then
        M.spectators[ctxt.senderID] = nil
        communications_tx.sendToPlayer(ctxt.senderID, "escortSpectateRemoved", spectateId)
    end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "LOBBY" or not session.joinable then return end
    local arena = services_escort.getArena()
    if not arena or not arena.enabled then return end
    if session.participants[ctxt.senderID] then return end
    if findSessionByParticipant(ctxt.senderID) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            services_lang.get("error.escort.alreadyInSession", ctxt.sender.lang))
    end
    if services_footballGrid and services_footballGrid.findSessionByParticipant(ctxt.senderID) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            "Leave your Football session before entering Escort")
    end
    local maxParticipants = #session.arenaSnapshot.deliverySpawns +
        #session.arenaSnapshot.interceptionSpawns
    if session.participants:length() >= maxParticipants then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            services_lang.get("error.escort.arenaFull", ctxt.sender.lang))
    end

    addParticipant(session, ctxt.senderID, ctxt.sender.playerName)
    updateAllReadyState(session)
    pushSessionUpdate(session)
    pushOpenSessionsList()
end

---@param ctxt BJSContext
---@param sessionId string
local function escortSpectate(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state == "LOBBY" or session.state == "FINISHED" then return end
    if findSessionByParticipant(ctxt.senderID) then
        return communications_tx.sendToPlayer(ctxt.senderID, "toast", "error",
            services_lang.get("error.escort.alreadyInSession", ctxt.sender.lang))
    end
    M.spectators[ctxt.senderID] = sessionId
    communications_tx.sendToPlayer(ctxt.senderID, "escortSpectateUpdate", buildBasePayload(session))
end

---@param ctxt BJSContext
local function escortStopSpectate(ctxt)
    if not ctxt.sender then return end
    local sessionId = M.spectators[ctxt.senderID]
    if not sessionId then return end
    M.spectators[ctxt.senderID] = nil
    communications_tx.sendToPlayer(ctxt.senderID, "escortSpectateRemoved", sessionId)
end

---@param session BJEscortSession
local function countActive(session)
    local delivery, interception = 0, 0
    session.participants:forEach(function(p)
        if p.eliminated then return end
        if p.team == "delivery" then
            delivery = delivery + 1
        elseif p.team == "interception" then
            interception = interception + 1
        end
    end)
    return delivery, interception
end

---@param session BJEscortSession
local function checkTeamWipeout(session)
    if session.state ~= "ESCORT" and session.state ~= "COUNTDOWN" then return end
    local delivery, interception = countActive(session)
    if delivery == 0 then
        endEscort(session, "interception", "deliveryWipedOut")
    elseif interception == 0 and (session.state == "ESCORT" or not session.debugSolo) then
        endEscort(session, "delivery", "interceptionWipedOut")
    end
end

---@param ctxt BJSContext
---@param sessionId string
local function escortLeave(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or not session.participants[ctxt.senderID] then return end

    local leaving = session.participants[ctxt.senderID]
    local wasCargo = leaving.isCargo
    if session.state == "ESCORT" and session.startedAt and services_escortLeaderboard and
        services_escortLeaderboard.recordParticipantLeft then
        services_escortLeaderboard.recordParticipantLeft(session.id, leaving)
    end
    session.participants[ctxt.senderID] = nil
    communications_tx.sendToPlayer(ctxt.senderID, "escortSessionRemoved", sessionId)
    if session.participants:length() == 0 then
        return removeSession(session)
    end
    if ctxt.senderID == session.starterID then
        session.starterID = session.participants:keys()[1]
    end

    if session.state == "LOBBY" then
        tryStartFromLobby(session)
    elseif session.state == "COUNTDOWN" or session.state == "ESCORT" then
        if wasCargo then
            -- cargo leaving mid-round is an interception win, same as the cargo being destroyed ;
            -- clear the slot first so the FINISHED payload/endEscort never points at a gone player
            session.cargoPlayerID = nil
            return endEscort(session, "interception", "cargoLeft")
        end
        checkTeamWipeout(session)
        checkAllVehiclesConfirmed(session)
    end
    if M.sessions[sessionId] then
        pushSessionUpdate(session)
        pushOpenSessionsList()
    end
end

---@param ctxt BJSContext
---@param sessionId string
local function escortCancel(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session then return end
    if session.starterID ~= ctxt.senderID and
        not services_permissions.isStaff(ctxt.sender.playerName) then
        return
    end
    removeSession(session)
end

---@param ctxt BJSContext
---@param sessionId string
---@param ready boolean
---@param model string?
local function escortReady(ctxt, sessionId, ready, model)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "LOBBY" then return end
    local participant = session.participants[ctxt.senderID]
    if not participant then return end

    participant.ready = ready == true
    if participant.ready and type(model) == "string" and model ~= "" then
        participant.vehicleModel = model
    end
    if participant.ready then
        tryStartFromLobby(session)
    else
        updateAllReadyState(session)
    end
    if M.sessions[sessionId] then
        pushSessionUpdate(session)
    end
end

---@param playerID integer
local function unreadyOnVehicleChange(playerID)
    local session = findSessionByParticipant(playerID)
    if not session or session.state ~= "LOBBY" then return end
    local participant = session.participants[playerID]
    if not participant or not participant.ready then return end
    participant.ready = false
    updateAllReadyState(session)
    pushSessionUpdate(session)
end

---@param ctxt BJSContext
---@param sessionId string
local function escortVehicleConfirmed(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "COUNTDOWN" then return end
    local participant = session.participants[ctxt.senderID]
    if not participant or participant.vehicleConfirmed then return end
    participant.vehicleConfirmed = true
    checkAllVehiclesConfirmed(session)
    pushSessionUpdate(session)
end

--- Periodic speed/position update from the cargo's own client (throttled client-side to ~2 Hz).
--- Server is the authority on what happens with that data: keeps the latest speed, keeps the
--- latest reported interceptor distance, and lets tickCargoSpeed (in onSlowUpdate) decide when the
--- cargo has been under minSpeed long enough to detonate. Stored without pushing a payload on
--- purpose — the 1 Hz onSlowUpdate handles that.
---@param ctxt BJSContext
---@param sessionId string
---@param speedKmh number
---@param closestInterceptorDistM number
local function escortCargoUpdate(ctxt, sessionId, speedKmh, closestInterceptorDistM)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "ESCORT" then return end
    if session.cargoPlayerID ~= ctxt.senderID then return end
    local participant = session.participants[session.cargoPlayerID]
    if not participant or participant.eliminated then return end
    participant.cargoSpeedKmh = tonumber(speedKmh) or 0
    participant.cargoLastUpdateAt = GetCurrentTime()
    -- 2.0 port note : 1.10.7 stored math.huge for "no interceptor reported". BeamJoy 2.0's JSON
    -- encoder turns infinity/NaN into JSON null (utils/jsonOld.lua), so the field would reach the
    -- client as null instead of a number. nil is the equivalent "not close" value for every reader
    -- here (tickCargoSpeed / escortCargoFinishCrossed both test `dist ~= nil`), and it is simply
    -- omitted from the payload.
    participant.cargoClosestInterceptorDistM = tonumber(closestInterceptorDistM)
end

--- Cargo's own client reports its vehicle was destroyed outright. This is ALWAYS an immediate
--- interception win (cargoDestroyed) : destruction never goes through the cargoRespawn* path, so the
--- round is not restarted with a fresh cargo and no automatic respawn follows. Distinct from the
--- gradual speed-drop detonation handled by tickCargoSpeed ; both end the round the same way, only the
--- winReason differs, and both are eligible for the detonation visual.
---@param ctxt BJSContext
---@param sessionId string
local function escortCargoDestroyed(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "ESCORT" then return end
    if session.cargoPlayerID ~= ctxt.senderID then return end
    local participant = session.participants[session.cargoPlayerID]
    if not participant or participant.eliminated then return end
    participant.eliminated = true
    endEscort(session, "interception", "cargoDestroyed")
end

--- Cargo's own client reports it just entered the resolved finish radius (route mode only ; the
--- radius test itself runs client-side against session.finish). Delivery wins outright when
--- interception is far away ; if an interceptor is close, the finish opens the overtime window
--- instead — the cargo then has to stay alive until it elapses (deliveredOvertime), and dying inside
--- it hands the round back to interception through the normal rules (tickCargoSpeed /
--- escortCargoDestroyed).
---@param ctxt BJSContext
---@param sessionId string
local function escortCargoFinishCrossed(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "ESCORT" then return end
    if session.settings.winCondition ~= "route" then return end
    if session.cargoPlayerID ~= ctxt.senderID then return end
    if session.overtimeStartedAt then return end -- already in the finish overtime window
    local cargo = session.participants[session.cargoPlayerID]
    if not cargo or cargo.eliminated then return end

    local dist = cargo.cargoClosestInterceptorDistM
    -- the client reports -1 when it cannot see any interceptor at all : that is "nobody close",
    -- i.e. a clean delivery, NOT a contested finish (a raw `dist > overtimeDistanceM` test would
    -- send -1 into the overtime branch and never let anyone win on a clear finish)
    local close = dist ~= nil and dist >= 0 and dist <= session.settings.overtimeDistanceM
    if not close then
        endEscort(session, "delivery", "delivered")
    else
        -- an interceptor is within range: the finish is challenged, so delivery has to survive
        -- settings.overtimeDurationSec longer to be credited with deliveredOvertime (tickOvertime)
        session.overtimeStartedAt = GetCurrentTime()
        session.overtimeDeadlineAt = session.overtimeStartedAt + session.settings.overtimeDurationSec
        pushSessionUpdate(session)
    end
end

--- A participant's own client reports a crash/reset (self-reported, matching Hunter's own accepted
--- trust model). Two branches :
---   - cargo : ordinary resets go through their own cargoRespawnLimit and stamp cargoRespawnGraceUntil
---     (a freeze that also exempts the fresh cargo from the anti-camp rule) ; exceeding the limit
---     eliminates the cargo and ends the round with cargoDestroyed. The distance block
---     (cargoRespawnBlockDistanceM) is enforced by the CLIENT, not here.
---   - everyone else : increments respawnCount and eliminates the participant once their team's
---     enabled/limit rules say so.
--- The client is responsible for actually enforcing the freeze duration and blocking further resets
--- past the limit (see escortRunner.lua's own onBJRequestRestrictions), server-side just tracks the
--- tallies so the payload carries the real respawnCount / cargoRespawnCount, same one Hunter's own
--- HUD reads.
---@param ctxt BJSContext
---@param sessionId string
local function escortRespawnTick(ctxt, sessionId)
    if not ctxt.sender then return end
    local session = M.sessions[sessionId]
    if not session or session.state ~= "ESCORT" then return end
    local participant = session.participants[ctxt.senderID]
    if not participant or participant.eliminated then return end

    if participant.isCargo then
        -- cargo respawns through the SAME reset path as everyone else: its own limit, plus a freeze
        -- grace so the anti-camp rule cannot instantly re-detonate the freshly reset (frozen) cargo
        participant.cargoRespawnCount = (participant.cargoRespawnCount or 0) + 1
        participant.cargoRespawnGraceUntil = GetCurrentTime() +
            (session.settings.cargoRespawnFreezeSec or 0)
        session._speedDropSince = nil
        local limit = session.settings.cargoRespawnLimit
        -- "> limit" : reaching the limit is still allowed (the client blocks resets at
        -- count >= limit), only exceeding it takes the cargo out for good
        if limit ~= nil and participant.cargoRespawnCount > limit then
            participant.eliminated = true
            -- a cargo that ran out of respawns has effectively been destroyed : end the round here
            -- instead of leaving a cargo-less round running (checkTeamWipeout alone could leave a
            -- zombie round when other delivery members are still active)
            return endEscort(session, "interception", "cargoDestroyed")
        end
    else
        participant.respawnCount = participant.respawnCount + 1
        -- explicit per-team lookup: the old `cond and a or b` idiom wrongly fell back to the
        -- interception values whenever a delivery value was absent (nil limit) or false (enabled)
        local limit, enabled
        if participant.team == "delivery" then
            limit = session.settings.deliveryRespawnLimit
            enabled = session.settings.deliveryRespawnEnabled
        else
            limit = session.settings.interceptionRespawnLimit
            enabled = session.settings.interceptionRespawnEnabled
        end
        -- "> limit" mirrors the client, which blocks a reset once count >= limit
        if not enabled or (limit ~= nil and participant.respawnCount > limit) then
            participant.eliminated = true
            checkTeamWipeout(session)
        end
    end
    pushSessionUpdate(session)
end

--- per-second cargo speed + overtime-window ticker, called from onSlowUpdate.
---
--- Anti-camp rule : the low-speed detonation does NOT depend on the overtime window. A cargo that
--- stands still (under settings.minSpeed) for settings.speedTimeoutSec seconds in a row detonates
--- and interception wins (speedTimeout), whether or not anyone is close — "the cargo may stand, but
--- not for long" is the anti-camp floor shared by both win conditions.
---
--- The overtime window itself is mode-specific :
---   - "timed" (Chase Clock) : purely a HUD tension signal, shown only on the final stretch — the
---     window arms only when the closest interceptor is inside settings.overtimeDistanceM AND at
---     most settings.overtimeDurationSec remains on the round clock, and it clears when it elapses
---     (tickOvertime) or when either condition stops holding.
---   - "route" : armed only by escortCargoFinishCrossed (a finish contested by a nearby
---     interceptor), never by proximity here — see the winCondition guard below.
---
--- Distances come from the cargo's own client (escortCargoUpdate), which reports -1 when it cannot
--- see any interceptor at all ; that is treated as "not close", same as a nil/absent report.
---@param session BJEscortSession
local function tickCargoSpeed(session)
    if session.state ~= "ESCORT" then return end
    local cargo = session.cargoPlayerID and session.participants[session.cargoPlayerID]
    if not cargo or cargo.eliminated then return end

    -- startup grace: until the cargo's client sends its first escortCargoUpdate there is no speed /
    -- distance truth at all. Judging that gap as "speed 0" would detonate the cargo during the
    -- initial load lag, so the anti-camp clock only starts once a real report has arrived.
    if cargo.cargoLastUpdateAt == nil then return end

    -- respawn grace: a freshly-respawned cargo is frozen and exempt from the anti-camp while still
    -- thawing out (cargoRespawnGraceUntil, stamped by escortRespawnTick's cargo branch)
    if cargo.cargoRespawnGraceUntil and GetCurrentTime() < cargo.cargoRespawnGraceUntil then
        return
    end

    -- effective speed: whatever the client reported, or 0 when the last report is stale (a
    -- silent cargo client is treated exactly like a stopped cargo)
    local effectiveSpeed = 0
    if cargo.cargoLastUpdateAt and GetCurrentTime() - cargo.cargoLastUpdateAt <= 3 then
        effectiveSpeed = cargo.cargoSpeedKmh or 0
    end

    -- anti-camp rule : a cargo that stands still (below minSpeed) for speedTimeoutSec in a row
    -- detonates and hands the round to interception. This is proximity-INDEPENDENT on purpose —
    -- "the cargo may stand, but not for long" applies whether or not an interceptor is nearby.
    if effectiveSpeed < session.settings.minSpeed then
        session._speedDropSince = session._speedDropSince or GetCurrentTime()
        if GetCurrentTime() - session._speedDropSince >= session.settings.speedTimeoutSec then
            cargo.eliminated = true
            return endEscort(session, "interception", "speedTimeout")
        end
    else
        session._speedDropSince = nil
    end

    -- overtime (proximity, timed mode ONLY) : this is the "final stretch" window — it only arms
    -- when the closest interceptor is within overtimeDistanceM AND the round has at most
    -- overtimeDurationSec left, so the HUD countdown appears for the closing seconds of the round
    -- instead of on every early approach (which would otherwise hold the window open almost the
    -- whole round). Tension signal only — the anti-camp rule above already decides the winner. In
    -- route mode the window is owned by escortCargoFinishCrossed instead (a contested finish), so
    -- proximity must not touch it. -1 is the client's "no interceptor in sight" sentinel.
    if session.settings.winCondition == "timed" then
        local dist = cargo.cargoClosestInterceptorDistM
        local close = dist ~= nil and dist >= 0 and dist <= session.settings.overtimeDistanceM
        local timeLeft = session.roundDeadlineAt and (session.roundDeadlineAt - GetCurrentTime()) or math.huge
        if close and timeLeft <= session.settings.overtimeDurationSec then
            if session.overtimeStartedAt == nil then
                session.overtimeStartedAt = GetCurrentTime()
                session.overtimeDeadlineAt = session.overtimeStartedAt + session.settings.overtimeDurationSec
            end
        else
            session.overtimeStartedAt = nil
            session.overtimeDeadlineAt = nil
        end
    end
end

--- overtime-window ticker, mode-specific :
---   - "route" : the window is the contested finish opened by escortCargoFinishCrossed. Surviving it
---     means delivery made it home anyway => deliveredOvertime.
---   - "timed" : the window is just the HUD proximity indicator, so elapsing it simply clears the
---     countdown and the next approach re-arms a fresh one. The round itself is decided by
---     tickRoundTimer (cargoSurvived) or the anti-camp rule, never here.
---@param session BJEscortSession
local function tickOvertime(session)
    if session.state ~= "ESCORT" or not session.overtimeDeadlineAt then return end
    if GetCurrentTime() >= session.overtimeDeadlineAt then
        if session.settings.winCondition == "route" then
            endEscort(session, "delivery", "deliveredOvertime")
        else
            -- timed: proximity indicator window simply resets
            session.overtimeStartedAt = nil
            session.overtimeDeadlineAt = nil
        end
    end
end

--- round-length ceiling (timed mode only): when the clock runs out with the cargo still alive,
--- delivery wins. In route mode roundDeadlineAt is never set at ESCORT entry (see beginEscort), so
--- this tick is a no-op there — the resolved finish point decides that mode instead.
---@param session BJEscortSession
local function tickRoundTimer(session)
    if session.state ~= "ESCORT" or not session.roundDeadlineAt then return end
    if GetCurrentTime() >= session.roundDeadlineAt then
        endEscort(session, "delivery", "cargoSurvived")
    end
end

--- ============================================================================================
--- Staff-only solo-testing debug tools ("/escort debug ..."), mirroring hunterGrid's own
--- ============================================================================================

---@param ctxt BJSContext
---@return string? error
local function escortDebugStart(ctxt)
    if findSessionByParticipant(ctxt.senderID) then
        return services_lang.get("error.escort.alreadyInSession", ctxt.sender.lang)
    end
    local sessionId = M.escortStart(ctxt, { debugSolo = true })
    if not sessionId then
        return services_lang.get("chat.command.escort.debug.startFailed", ctxt.sender.lang)
    end
    M.escortReady(ctxt, sessionId, true)
end

---@param ctxt BJSContext
---@param session BJEscortSession
---@param team "delivery"|"interception"
---@return string? error
local function escortDebugSetTeam(ctxt, session, team)
    if session.state ~= "COUNTDOWN" and session.state ~= "ESCORT" then
        return services_lang.get("chat.command.escort.debug.notActive", ctxt.sender.lang)
    end
    local participant = session.participants[ctxt.senderID]
    if not participant then return end
    session.participants:forEach(function(p) p.isCargo = false end)
    participant.team = team
    -- with a single participant, always make them cargo if they're on delivery, so the whole
    -- speed/hold pipeline has something to exercise
    if team == "delivery" then
        participant.isCargo = true
        session.cargoPlayerID = ctxt.senderID
    else
        session.cargoPlayerID = nil
    end
    -- regenerate this one participant's spawn from the new team's list
    local arena = session.arenaSnapshot
    local list = team == "delivery" and arena.deliverySpawns or arena.interceptionSpawns
    local slot = table.random(list)
    if slot then participant.spawnPos, participant.spawnDir = slot.pos, slot.dir end
    pushSessionUpdate(session)
end

---@param ctxt BJSContext
---@param session BJEscortSession
---@param winner BJEscortWinner
---@return string? error
local function escortDebugFinish(ctxt, session, winner)
    if session.state ~= "COUNTDOWN" and session.state ~= "ESCORT" then
        return services_lang.get("chat.command.escort.debug.notActive", ctxt.sender.lang)
    end
    endEscort(session, winner, "debug")
end

---@param ctxt BJSContext
---@param args string[]
local function chatEscortDebug(ctxt, args)
    if not services_permissions.isStaff(ctxt.sender.playerName) then
        return services_chat.directSend(ctxt.senderID,
            services_lang.get("chat.command.escort.debug.staffOnly", ctxt.sender.lang),
            services_chat.COLORS.ERROR)
    end
    local sub = args[2] and args[2]:lower()
    local usage = function()
        services_chat.directSend(ctxt.senderID,
            services_lang.get("chat.command.escort.debug.usage", ctxt.sender.lang),
            services_chat.COLORS.ERROR)
    end

    if sub == "start" then
        local err = escortDebugStart(ctxt)
        if err then
            return services_chat.directSend(ctxt.senderID, err, services_chat.COLORS.ERROR)
        end
        return services_chat.directSend(ctxt.senderID,
            services_lang.get("chat.command.escort.debug.started", ctxt.sender.lang))
    end

    -- Test-only scaffolding until the Main -> Activities -> Escort lobby UI exists: opens a real
    -- (non-debug) joinable lobby straight from chat, so a round can be exercised with several
    -- players instead of the solo debug path. Everyone else then uses the regular /escort join and
    -- /escort ready commands, exactly as the future UI will drive them. Remove this branch once the
    -- Activities window ships.
    if sub == "lobby" then
        if findSessionByParticipant(ctxt.senderID) then
            return services_chat.directSend(ctxt.senderID,
                services_lang.get("error.escort.alreadyInSession", ctxt.sender.lang),
                services_chat.COLORS.ERROR)
        end
        local sessionId = M.escortStart(ctxt, {})
        if not sessionId then
            return services_chat.directSend(ctxt.senderID,
                services_lang.get("chat.command.escort.debug.startFailed", ctxt.sender.lang),
                services_chat.COLORS.ERROR)
        end
        return services_chat.directSend(ctxt.senderID,
            services_lang.get("chat.command.escort.debug.lobbyOpened", ctxt.sender.lang))
    end

    local session = findSessionByParticipant(ctxt.senderID)
    if not session then
        return services_chat.directSend(ctxt.senderID,
            services_lang.get("chat.command.escort.notInSession", ctxt.sender.lang),
            services_chat.COLORS.ERROR)
    end

    if sub == "team" then
        local team = args[3] and args[3]:lower()
        if team ~= "delivery" and team ~= "interception" then return usage() end
        local err = escortDebugSetTeam(ctxt, session, team)
        if err then
            return services_chat.directSend(ctxt.senderID, err, services_chat.COLORS.ERROR)
        end
        return services_chat.directSend(ctxt.senderID,
            string.format("%s %s", services_lang.get("chat.command.escort.debug.teamSet",
                ctxt.sender.lang), team))
    elseif sub == "finish" then
        local winner = args[3] and args[3]:lower()
        if winner ~= "delivery" and winner ~= "interception" then return usage() end
        local err = escortDebugFinish(ctxt, session, winner)
        if err then
            return services_chat.directSend(ctxt.senderID, err, services_chat.COLORS.ERROR)
        end
        return services_chat.directSend(ctxt.senderID,
            string.format("%s %s", services_lang.get("chat.command.escort.debug.finished",
                ctxt.sender.lang), winner))
    end
    return usage()
end

---@param ctxt BJSContext
---@param args string[]
---@param command BJChatCommand
local function chatEscort(ctxt, args, command)
    local sub = args[1] and args[1]:lower()
    if sub == "debug" then return chatEscortDebug(ctxt, args) end
    if not table.includes({ "join", "leave", "ready", "cancel" }, sub) then
        return services_chat.directSend(ctxt.senderID,
            string.format("%s : %s -> %s",
                services_lang.get("chat.command.usage", ctxt.sender.lang),
                services_lang.get(command.commandKey, ctxt.sender.lang),
                services_lang.get(command.descKey, ctxt.sender.lang)),
            services_chat.COLORS.ERROR)
    end

    if sub == "join" then
        local open = M.sessions:find(function(s) return s.state == "LOBBY" and s.joinable end)
        if not open then
            return services_chat.directSend(ctxt.senderID,
                services_lang.get("chat.command.escort.noneOpen", ctxt.sender.lang),
                services_chat.COLORS.ERROR)
        end
        return M.escortJoin(ctxt, open.id)
    end

    local session = findSessionByParticipant(ctxt.senderID)
    if not session then
        return services_chat.directSend(ctxt.senderID,
            services_lang.get("chat.command.escort.notInSession", ctxt.sender.lang),
            services_chat.COLORS.ERROR)
    end

    if sub == "leave" then
        M.escortLeave(ctxt, session.id)
        services_chat.directSend(ctxt.senderID,
            services_lang.get("chat.command.escort.left", ctxt.sender.lang))
    elseif sub == "ready" then
        local participant = session.participants[ctxt.senderID]
        local nowReady = not participant.ready
        M.escortReady(ctxt, session.id, nowReady)
        services_chat.directSend(ctxt.senderID,
            services_lang.get(nowReady and "chat.command.escort.readyOn" or "chat.command.escort.readyOff",
                ctxt.sender.lang))
    elseif sub == "cancel" then
        local sessionId = session.id
        M.escortCancel(ctxt, sessionId)
        if M.sessions[sessionId] then
            services_chat.directSend(ctxt.senderID,
                services_lang.get("chat.command.error.noPermission", ctxt.sender.lang),
                services_chat.COLORS.ERROR)
        else
            services_chat.directSend(ctxt.senderID,
                services_lang.get("chat.command.escort.cancelled", ctxt.sender.lang))
        end
    end
end

local function onInit()
    communications_rx.addHandler("escortStart", M.escortStart)
    communications_rx.addHandler("escortJoin", M.escortJoin)
    communications_rx.addHandler("escortLeave", M.escortLeave)
    communications_rx.addHandler("escortCancel", M.escortCancel)
    communications_rx.addHandler("escortReady", M.escortReady)
    communications_rx.addHandler("escortVehicleConfirmed", M.escortVehicleConfirmed)
    communications_rx.addHandler("escortCargoUpdate", M.escortCargoUpdate)
    communications_rx.addHandler("escortCargoDestroyed", M.escortCargoDestroyed)
    communications_rx.addHandler("escortCargoFinishCrossed", M.escortCargoFinishCrossed)
    communications_rx.addHandler("escortRespawnTick", M.escortRespawnTick)
    communications_rx.addHandler("escortSpectate", M.escortSpectate)
    communications_rx.addHandler("escortStopSpectate", M.escortStopSpectate)

    services_chatCommands.addCommand("escort", "chat.command.escort.desc", M.chatEscort,
        { commandKey = "chat.command.escort.command" })
end

--- per-second tick : cargo anti-camp speed monitor + overtime-window ticker + round timer, iterated
--- across every live session. Also the ESCORT session-payload refresh : cargoSpeedKmh,
--- cargoClosestInterceptorDistM, overtimeSecondsLeft, roundSecondsLeft, respawnCount and
--- cargoRespawnCount only change
--- while the round runs and are not pushed by the events that mutate them (escortCargoUpdate stores
--- without pushing, by design — it fires at 2 Hz per cargo), so without this 1 Hz push every client
--- HUD would freeze at its start-of-round values.
local function onSlowUpdate()
    M.sessions:forEach(function(session)
        if session.state == "ESCORT" then
            tickCargoSpeed(session)
            if M.sessions[session.id] then -- tickCargoSpeed may have just ended the session
                tickOvertime(session)
            end
            -- round-length ceiling : the clock delivery has to survive. Same liveness guard as
            -- tickOvertime above.
            if M.sessions[session.id] then tickRoundTimer(session) end
            -- tickCargoSpeed/tickRoundTimer can end the round (detonation / round timer expiry) and
            -- remove the session ; only push if it is still alive and actually in ESCORT
            if M.sessions[session.id] and session.state == "ESCORT" then
                pushSessionUpdate(session)
            end
        end
    end)
end

---@param playerID integer
local function onPlayerDisconnect(playerID)
    M.spectators[playerID] = nil
    M.sessions:forEach(function(session)
        if not session.participants[playerID] then return end

        if session.state == "LOBBY" then
            session.participants[playerID] = nil
            if session.participants:length() == 0 then
                return removeSession(session)
            end
            if playerID == session.starterID then
                session.starterID = session.participants:keys()[1]
            end
            tryStartFromLobby(session)
            pushSessionUpdate(session)
            pushOpenSessionsList()
        elseif session.state == "COUNTDOWN" or session.state == "ESCORT" then
            local leaving = session.participants[playerID]
            if session.state == "ESCORT" and session.startedAt and services_escortLeaderboard and
                services_escortLeaderboard.recordParticipantLeft then
                services_escortLeaderboard.recordParticipantLeft(session.id, leaving)
            end
            local wasCargo = session.participants[playerID].isCargo
            session.participants[playerID] = nil
            if session.participants:length() == 0 then
                return removeSession(session)
            end
            if wasCargo then
                -- same as escortLeave : drop the cargo slot before ending the round
                session.cargoPlayerID = nil
                return endEscort(session, "interception", "cargoLeft")
            end
            checkTeamWipeout(session)
            checkAllVehiclesConfirmed(session)
            if M.sessions[session.id] then
                pushSessionUpdate(session)
            end
        end
    end)
end

--- the map changed : every session on the old map is over (2.0's derbyGrid.lua does the same, since
--- an arena snapshot belongs to one map and its spawns/finish points are meaningless on the next)
local function onMapChanged()
    M.sessions:forEach(function(session) removeSession(session) end)
end

M.onInit = onInit
M.onSlowUpdate = onSlowUpdate
M.onPlayerDisconnect = onPlayerDisconnect
M.onMapChanged = onMapChanged

M.findSessionByParticipant = findSessionByParticipant
M.summarize = summarize
M.escortStart = escortStart
M.escortJoin = escortJoin
M.escortLeave = escortLeave
M.escortCancel = escortCancel
M.escortReady = escortReady
M.unreadyOnVehicleChange = unreadyOnVehicleChange
M.escortVehicleConfirmed = escortVehicleConfirmed
M.escortCargoUpdate = escortCargoUpdate
M.escortCargoDestroyed = escortCargoDestroyed
M.escortCargoFinishCrossed = escortCargoFinishCrossed
M.escortRespawnTick = escortRespawnTick
M.escortSpectate = escortSpectate
M.escortStopSpectate = escortStopSpectate
M.chatEscort = chatEscort
M.onVehicleConfirmTimeout = onVehicleConfirmTimeout

-- TODO(escort-2.0) : integrations deliberately left out of this server port :
--   * services_vehicles : wired up in the overlay's own copy of services/vehicles.lua
--     (services_escortGrid.unreadyOnVehicleChange(playerID) next to the four existing grids). That
--     overlay file MUST be part of any build/overlay apply, or lobby ready state stops resetting on
--     a vehicle swap.
--   * services_crews / services_lobbyInvites / services_discord / server locales : wired up through
--     the overlay's own copies of services/crews.lua (pullIn "escort" -> escortJoin),
--     services/lobbyInvites.lua (KINDS.escort) and services/discord.lua (onEscortEnd, called by
--     endEscort below), plus the escort keys in locales/en-US.json. Those overlay files MUST be part
--     of any build/overlay apply too.
--   * services_discord : only the round END is posted (onEscortEnd) ; there is no round-START post,
--     and the Escort webhook toggle still has to be exposed in the client's
--     Config > General > Discord table (services/discord.lua's TOGGLES already defaults it off).
--   * client notices.lua : its KINDS / PULLED tables don't know "escort" yet, so an escort lobby
--     invite or crew pull is accepted server-side but silently ignored by the notification stack
--     until the client port adds those entries.
--   * services_props : per-round placed props (escortGrid 1.10.7 spawns none server-side ; clients
--     read arena props, see escort.lua's TODO).
--   * a real Activities/lobby UI for escort (the /escort chat command, including its temporary
--     "debug lobby" branch, is the only way to open a session for now).

return M
