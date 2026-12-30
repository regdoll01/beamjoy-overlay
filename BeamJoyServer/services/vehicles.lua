local M = {
    WALKING = "unicycle",

    --- Vehicles owned by an activity itself (Football's match ball) are not part of a player's car
    --- allowance. BeamMP deletes a rejected spawn on the spot, and the activity's owner client then
    --- retries it forever, so an activity can register a narrow predicate here to skip the cap.
    --- It is only ever consulted for the per-player vehicleCap, never for permissions or limits
    --- enforced by BeamMP itself.
    ---@type (fun(player: BJSPlayer, jbeam: string, vehData: ServerVehicleConfig): boolean)[]
    modeOwnedSpawnPredicates = {},
    --- Mode-specific hard denials for a narrowly reserved live spawn pool. False/no result leaves
    --- ordinary vehicle policy untouched; unlike a cap exemption, true rejects the spawn outright.
    modeOwnedSpawnDenyPredicates = {},
}

---@param predicate fun(player: BJSPlayer, jbeam: string, vehData: ServerVehicleConfig): boolean
local function addModeOwnedSpawnPredicate(predicate)
    if type(predicate) == "function" then
        M.modeOwnedSpawnPredicates[#M.modeOwnedSpawnPredicates + 1] = predicate
    end
end

---@param predicate fun(player: BJSPlayer, jbeam: string, vehData: ServerVehicleConfig): boolean
local function addModeOwnedSpawnDenyPredicate(predicate)
    if type(predicate) == "function" then
        M.modeOwnedSpawnDenyPredicates[#M.modeOwnedSpawnDenyPredicates + 1] = predicate
    end
end

local function isModeOwnedSpawnDenied(player, jbeam, vehData, vehID)
    for _, predicate in ipairs(M.modeOwnedSpawnDenyPredicates) do
        local ok, denied = pcall(predicate, player, jbeam, vehData, vehID)
        if ok and denied == true then return true end
    end
    return false
end

---@param player BJSPlayer
---@param jbeam string
---@param vehData ServerVehicleConfig
---@param vehID integer? native vehicle ID for predicates that track a bounded mode pool
---@return boolean
local function isModeOwnedSpawn(player, jbeam, vehData, vehID)
    for _, predicate in ipairs(M.modeOwnedSpawnPredicates) do
        local ok, owned = pcall(predicate, player, jbeam, vehData, vehID)
        if ok and owned == true then return true end
    end
    return false
end

---@param model string
---@return boolean
local function isAi(model)
    return type(model) == "string" and model:lower():find("traffic") ~= nil
end

local function onInit()
    if services_ghostTrafficPool then
        addModeOwnedSpawnDenyPredicate(services_ghostTrafficPool.denySpawn)
        addModeOwnedSpawnPredicate(services_ghostTrafficPool.admitSpawn)
    end
    communications_rx.addHandler("updateCurrentVehicle", M.updateCurrentVehicle)
    communications_rx.addHandler("deletePlayerVehicles", M.deletePlayerVehicles)
    communications_rx.addHandler("deleteVehicle", M.deleteVehicle)
    communications_rx.addHandler("explodeVehicle", M.explodeVehicle)
    communications_rx.addHandler("launchVehicle", M.launchVehicle)
    communications_rx.addHandler("updateVehicleGhost", M.updateGhost)
end

--- a real (non-walking) vehicle joins the player's list, within their group's vehicle cap unless the
--- spawn belongs to an activity (modeOwned)
---@param player BJSPlayer
---@param group table
---@param vehID integer
---@param vehData ServerVehicleConfig
---@param jbeam string
---@param modeOwned boolean? skip the per-player car cap for a mode-owned spawn
---@return boolean added false : the cap is reached
local function addVehicle(player, group, vehID, vehData, jbeam, modeOwned)
    if not modeOwned and group.vehicleCap > -1 then
        local currentCount = player.vehicles:filter(function(v) return not v.isAi end):length()
        if currentCount >= group.vehicleCap then
            return false -- maximum vehicles reached
        end
    end

    player.vehicles[vehID] = {
        vid = vehData.vid,
        pid = vehData.pid,
        vehicleID = vehID,
        serverVehicleID = string.format("%d-%d", vehData.pid, vehID),
        froze = false,
        shut = false,
        jbeam = jbeam,
        parts = vehData.vcf.parts,
        paints = vehData.vcf.paints,
        isAi = isAi(jbeam) or (services_ghostTrafficPool and services_ghostTrafficPool.ownsVehicle(player.playerID, vehID)) or false,
    }

    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "updatePlayer",
        player.playerName, services_players.publicView(player))
    return true
end

---@param playerID integer
---@param vehID integer
---@param vehDataStr string
---@return 1? reject
local function onVehicleSpawn(playerID, vehID, vehDataStr)
    local s, e = vehDataStr:find('%{')
    vehDataStr = s and vehDataStr:sub(s) or ""
    local data = utils_json.parse(vehDataStr)
    ---@type ServerVehicleConfig?
    local vehData = type(data) == "table" and data or nil
    if not vehData then return 1 end

    local playerName = MP.GetPlayerName(playerID)
    ---@type BJSPlayer
    local player = services_players.players[playerName]
    if not player then return 1 end
    local groupIndex = services_groups.getGroupIndex(player.group)
    if not groupIndex then return 1 end
    local group = services_groups.data[groupIndex]

    -- TODO check permissions to spawn (policy, unicycle, vehType, AI, model blacklisted)

    local jbeam = tostring(vehData.jbm or vehData.vcf.model or vehData.vcf.mainPartName)
    if jbeam ~= M.WALKING then
        if isModeOwnedSpawnDenied(player, jbeam, vehData, vehID) then return 1 end
        local modeOwned = isModeOwnedSpawn(player, jbeam, vehData, vehID)
        if not addVehicle(player, group, vehID, vehData, jbeam, modeOwned) then
            local avalanche = services_avalanche
            if avalanche and type(avalanche.onNativeVehicleSpawnRejected) == "function" then
                local currentCount = player.vehicles:filter(function(v) return not v.isAi end):length()
                avalanche.onNativeVehicleSpawnRejected(playerID, vehID, jbeam, vehData, group, currentCount)
            end
            if modeOwned and avalanche and type(avalanche.onNativeVehicleRegistrationFailed) == "function" then
                avalanche.onNativeVehicleRegistrationFailed(playerID, vehID)
            end
            return 1
        end
        if modeOwned then
            local avalanche = services_avalanche
            if avalanche and type(avalanche.resolvePropConfig) == "function"
                and type(avalanche.onNativeVehicleRegistered) == "function" then
                local config = avalanche.resolvePropConfig(jbeam, vehData)
                avalanche.onNativeVehicleRegistered(playerID, vehID, player.vehicles[vehID], config)
            end
        end
    else
        if not services_config.data.AllowWalking then
            return 1
        end
    end
end

---@param playerID integer
---@param vehID integer
---@param vehDataStr string
local function onVehicleReset(playerID, vehID, vehDataStr)
    local s, e = vehDataStr:find('%{')
    vehDataStr = s and vehDataStr:sub(s) or ""
    local data = utils_json.parse(vehDataStr)
    ---@type PosRot?
    local vehData = type(data) == "table" and data or nil
    if not vehData then return end
end

---@param playerID integer
---@param vehID integer
---@param vehDataStr string
---@return integer? reject
local function onVehicleEdited(playerID, vehID, vehDataStr)
    if services_ghostTrafficPool and services_ghostTrafficPool.ownsVehicle(playerID, vehID) then return 1 end
    local s, e = vehDataStr:find('%{')
    vehDataStr = s and vehDataStr:sub(s) or ""
    local data = utils_json.parse(vehDataStr)
    ---@type ServerVehicleConfig?
    local vehData = type(data) == "table" and data or nil
    if not vehData then return 1 end

    local jbeam = tostring(vehData.jbm or vehData.vcf.model or vehData.vcf.mainPartName)

    local playerName = MP.GetPlayerName(playerID)
    if not services_players.players[playerName] then return 1 end

    if jbeam == M.WALKING then
        local was = services_players.players[playerName].vehicles[vehID]
        services_players.players[playerName].vehicles[vehID] = nil
        if was then
            communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "updatePlayer",
                playerName, services_players.publicView(services_players.players[playerName]))
        end
        return
    end
    if not services_players.players[playerName].vehicles[vehID] then
        -- Real, confirmed bug (direct report: a guest with a 1-vehicle cap, walking, "can't spawn
        -- a car and gets put in the nearest vehicle"): picking a car while on the unicycle
        -- REPLACES the unicycle, which BeamMP sends as an edit of that vehicle, not a spawn. The
        -- unicycle is never in the list, so every such edit was rejected. It's a new vehicle as far
        -- as the cap goes : counted and added like a spawn. (Not the whole story : BeamMP-Server
        -- itself destroys any edit of a unicycle into something else, whatever this returns, so
        -- the client's vehicleSelector.lua spawns a new car instead of replacing a unicycle)
        local player = services_players.players[playerName]
        local groupIndex = services_groups.getGroupIndex(player.group)
        local group = groupIndex and services_groups.data[groupIndex]
        if not group or not addVehicle(player, group, vehID, vehData, jbeam) then return 1 end
        return
    end

    local veh = services_players.players[playerName].vehicles[vehID]
    veh.jbeam = jbeam
    veh.parts = vehData.vcf.parts
    veh.paints = vehData.vcf.paints
    veh.isAi = isAi(jbeam)

    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "updatePlayer",
        playerName, services_players.publicView(services_players.players[playerName]))

    -- per direct report: "ready" is a snapshot commitment ("the vehicle I'm about to race is
    -- locked in as-is"), so any real config/tuning change (BeamMP fires this same event for both,
    -- along with everything else that touches the vehicle's .pc) has to invalidate it, in whatever
    -- grid/lobby this player currently happens to be readied up in, if any
    services_raceGrid.unreadyOnVehicleChange(playerID)
    services_hunterGrid.unreadyOnVehicleChange(playerID)
    services_infectedGrid.unreadyOnVehicleChange(playerID)
    services_derbyGrid.unreadyOnVehicleChange(playerID)
    services_escortGrid.unreadyOnVehicleChange(playerID)
end

---@param playerID integer
---@param vehID integer
---@param rawPaintData string
local function onVehiclePaintChanged(playerID, vehID, rawPaintData)
    local data = utils_json.parse(rawPaintData)
    ---@type NGPaint[]? max 3 indices
    local paintData = type(data) == "table" and data or nil
end

---@param playerID integer
---@param vehID integer
local function onVehicleDeleted(playerID, vehID)
    local nativeID = tonumber(vehID)
    if nativeID == nil then return end
    if services_ghostTrafficPool then services_ghostTrafficPool.onVehicleDeleted(playerID, nativeID) end
    local playerName = MP.GetPlayerName(playerID)
    local player = services_players.players[playerName]
    if not player then return 1 end

    local vehicles = player.vehicles
    local registered = vehicles[nativeID]
    if registered then
        -- Preserve the exact removed registration as evidence, but publish the
        -- mode vacancy only after the native ID is absent from the server registry.
        vehicles[nativeID] = nil
        local avalanche = services_avalanche
        if avalanche and type(avalanche.onNativeVehicleDeleted) == "function" then
            avalanche.onNativeVehicleDeleted(playerID, nativeID, registered)
        end
        communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "updatePlayer",
            playerName, services_players.publicView(player))
    end
end

---@param ctxt BJSContext
---@param vid integer
local function updateCurrentVehicle(ctxt, vid)
    if ctxt.sender then
        ctxt.sender.currentVehicle = vid
        communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "updatePlayer",
            ctxt.sender.playerName, services_players.publicView(ctxt.sender))
    end
end

--- Removes a vehicle for real, for everyone.
---
--- This used to ask the owner's client to delete it, which only works while that client still has
--- the object. BeamMP's own MPVehicleGE.onVehicleDestroyed sends its removal packet ONLY inside
--- `if vehicle.isLocal`, so a client that has already dropped its copy of a car -- for any reason
--- -- deletes nothing and tells nobody, and the car goes on living on the server and in every
--- other player's game, with nothing left that can ever remove it. That is the reported "car that
--- isn't on my screen but is on everyone else's", and the grey sphere left where it was is
--- BeamMP's own blobColorDeleted marker saying exactly that : still on the server, gone here.
---
--- MP.RemoveVehicle removes it at the server and propagates to every client, needing no
--- cooperation from the owner's game, so it works on a car that nobody's client can still see.
---@param player BJSPlayer
---@param veh table one of player.vehicles, keyed by BeamMP's own vehicle ID
local function removeVehicle(player, veh)
    local nativeID = tonumber(veh.vehicleID)
    if nativeID ~= nil and services_ghostTrafficPool then
        services_ghostTrafficPool.onVehicleDeleted(player.playerID, nativeID)
    end
    local registered = player.vehicles[veh.vehicleID]
    MP.RemoveVehicle(player.playerID, veh.vehicleID)
    -- MP.RemoveVehicle is not documented to raise onVehicleDeleted, so the record is dropped here
    -- rather than waited for. If that hook does fire as well it finds the entry already gone and
    -- does nothing, so this is safe either way
    if player.vehicles[veh.vehicleID] then
        player.vehicles[veh.vehicleID] = nil
        local avalanche = services_avalanche
        if nativeID ~= nil and registered and avalanche and type(avalanche.onNativeVehicleDeleted) == "function" then
            avalanche.onNativeVehicleDeleted(player.playerID, nativeID, registered)
        end
        communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "updatePlayer",
            player.playerName, services_players.publicView(player))
    end
end

---@param ctxt BJSContext
---@param targetName string
local function deletePlayerVehicles(ctxt, targetName)
    if not ctxt.sender then return end
    if not services_permissions.isStaff(ctxt.sender.playerName) then return end

    local target = services_players.players[targetName]
    if not target then return end

    target.vehicles:filter(function(v)
        return not v.isAi
    end):forEach(function(v)
        removeVehicle(target, v)
    end)
end

---@param ctxt BJSContext
---@param targetName string
---@param vid integer
local function deleteVehicle(ctxt, targetName, vid)
    if not ctxt.sender then return end
    if not services_permissions.isStaff(ctxt.sender.playerName) then return end

    local target = services_players.players[targetName]
    if not target then return end

    local targetVeh = target.vehicles:find(function(v) return v.vid == vid end)
    if not targetVeh then return end

    removeVehicle(target, targetVeh)
end

---@param ctxt BJSContext
---@param vid integer
local function explodeVehicle(ctxt, vid)
    if not ctxt.sender then return end
    if not services_permissions.isStaff(ctxt.sender.playerName) then return end

    local targetVeh
    services_players.players:forEach(function(p)
        if targetVeh then return end
        targetVeh = table.find(p.vehicles, function(v) return v.vid == vid end)
    end)
    if not targetVeh then return end

    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "explodeVehicle", vid)
end

---@param ctxt BJSContext
---@param vid integer
local function launchVehicle(ctxt, vid)
    if not ctxt.sender then return end
    if not services_permissions.isStaff(ctxt.sender.playerName) then return end

    local targetVeh
    services_players.players:forEach(function(p)
        if targetVeh then return end
        targetVeh = table.find(p.vehicles, function(v) return v.vid == vid end)
    end)
    if not targetVeh then return end

    communications_tx.sendToPlayer(communications_tx.ALL_PLAYERS, "launchVehicle", vid)
end

-- POSITIONS, for checks that shouldn't trust what a client says (activity results). BeamMP's own
-- copy of each vehicle's position, a few updates behind at most

---@param point any {x, y, z} or {1, 2, 3}
---@return number?, number?, number?
local function coords(point)
    if type(point) ~= "table" then return nil end
    local x, y, z = tonumber(point.x or point[1]), tonumber(point.y or point[2]), tonumber(point.z or point[3])
    if not x or not y or not z then return nil end
    return x, y, z
end

--- MP.GetPositionRaw's second value is its error : an empty string when there's none (real bug :
--- reading any value there as an error threw every position away, and every check below then
--- refused races' gates, hunters' checkpoints and infected tags)
---@param err any
---@return boolean
local function positionError(err)
    return err ~= nil and err ~= ""
end

--- the positions of a player's vehicles (traffic left out) : nil when this server can't read
--- positions at all, then the callers skip their check rather than block everyone
---@param playerID integer
---@return {pos: number[], vel: number[]?}[]?
local function playerPositions(playerID)
    if not MP.GetPositionRaw then return nil end
    local res = {}
    local player = services_players.players:find(function(p) return p.playerID == playerID end)
    if not player then return res end
    for vehID, v in pairs(player.vehicles) do
        if not v.isAi then
            local ok, raw, err = pcall(MP.GetPositionRaw, playerID, vehID)
            if ok and not positionError(err) and type(raw) == "table" and coords(raw.pos) then
                res[#res + 1] = raw
            end
        end
    end
    return res
end

--- the distance from the nearest of a player's vehicles to a point : nil when it isn't known (the
--- server can't read positions, or knows none of that player's cars yet), so the check is skipped
--- rather than refusing a real racer
---@param playerID integer
---@param point any {x, y, z} or {1, 2, 3}
---@return number?
local function distanceToPoint(playerID, point)
    local positions = playerPositions(playerID)
    local px, py, pz = coords(point)
    if not positions or not px then return nil end
    local best = math.huge
    for _, raw in ipairs(positions) do
        local x, y, z = coords(raw.pos)
        best = math.min(best, math.sqrt((x - px) ^ 2 + (y - py) ^ 2 + (z - pz) ^ 2))
    end
    if best == math.huge then return nil end
    return best
end

--- the shortest distance between any vehicle of one player and any of another : nil when it
--- isn't known, as distanceToPoint
---@param playerA integer
---@param playerB integer
---@return number?
local function distanceBetweenPlayers(playerA, playerB)
    local a, b = playerPositions(playerA), playerPositions(playerB)
    if not a or not b then return nil end
    local best = math.huge
    for _, ra in ipairs(a) do
        local ax, ay, az = coords(ra.pos)
        for _, rb in ipairs(b) do
            local bx, by, bz = coords(rb.pos)
            best = math.min(best, math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2))
        end
    end
    if best == math.huge then return nil end
    return best
end

---@param ctxt BJSContext
---@param vid integer the sender's own vid for their own vehicle, also the cross-client-stable
---remoteVID every other client's own copy of this vehicle carries (see the client-side
---"updateVehicleGhost" handler's own comment); relaying it unmodified below is
---correct even though it's only ever looked up here against the SENDER's own vehicle list
---@param state boolean
local function updateGhost(ctxt, vid, state)
    if type(vid) ~= "number" or type(state) ~= "boolean" then
        LogError("updateGhost called with invalid parameters")
        dump({ vid = vid, state = state })
        return
    end
    if not ctxt.sender then return end
    local veh = ctxt.sender.vehicles:find(function(v) return v.vid == vid end)
    if not veh or veh.ghost == state then return end

    veh.ghost = state == true
    services_players.players:forEach(function(p)
        if p.playerID == ctxt.senderID then return end
        communications_tx.sendToPlayer(p.playerID, "updateVehicleGhost", vid, state)
    end)
end

M.onInit = onInit
M.onVehicleSpawn = onVehicleSpawn
M.onVehicleReset = onVehicleReset
M.onVehicleEdited = onVehicleEdited
M.onVehiclePaintChanged = onVehiclePaintChanged
M.onVehicleDeleted = onVehicleDeleted

M.addModeOwnedSpawnPredicate = addModeOwnedSpawnPredicate
M.isModeOwnedSpawn = isModeOwnedSpawn
M.addModeOwnedSpawnDenyPredicate = addModeOwnedSpawnDenyPredicate
M.isModeOwnedSpawnDenied = isModeOwnedSpawnDenied

M.updateCurrentVehicle = updateCurrentVehicle
M.playerPositions = playerPositions
M.distanceToPoint = distanceToPoint
M.distanceBetweenPlayers = distanceBetweenPlayers
M.deletePlayerVehicles = deletePlayerVehicles
M.deleteVehicle = deleteVehicle
M.explodeVehicle = explodeVehicle
M.launchVehicle = launchVehicle
M.updateGhost = updateGhost

return M
