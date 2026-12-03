-- === FILE: BeamJoyClient/lua/ge/extensions/beamjoy/escort.lua ===
--- Client-side cache mirror for the current map's Escort arena (a single object, like
--- hunter.lua's own arena mirror) plus, in route mode only, the arena's resolved race
--- (`M.route`, shipped as `caches.escortRoute`). Timed ("Chase Clock") arenas have no route, so
--- the mirror is nil for them.
---
--- The route payload carries the whole race (`name`, `gates`, `loopable`, `branchingEnabled`), but
--- this client only ever reads `name`, for the editor / start-panel race label. Finish detection is
--- driven by `session.finish` in escortRunner.lua, not by the route's gates, so no gate or
--- checkpoint state is tracked here.
---
--- 2.0 port : the module contract is unchanged from 1.10.7 (same cache keys, same UI message
--- names, same legacy-import wiring as derby.lua). Only the registration changed (main.lua's
--- dependency list) ; in-world markers stay in escortMarkers.lua / escortRunner.lua, and this file
--- now owns the arena's Big Map pin (onBJRequestBigmapPOIs, like derby.lua).

local M = {
    dependencies = {},

    ---@type BJEscortArena?
    data = nil,

    ---@type {raceId: integer?, name: string, gates: BJRaceGate[], loopable: boolean, branchingEnabled: boolean}?
    route = nil,

    -- the Big Map pin's atlas icon (a MAP pin, not the sidebar card's font icon : see bigmap.lua's
    -- own note on the two icon sets). The delivery pin is delivery.lua's own depot marker.
    MARKER_ICON = "poi_delivery_round",
    -- the sidebar card's icon font name, matching the bjEscortArenas group's icon in bigmap.lua
    CARD_ICON = "deliveryTruck",
}

local function onInit()
    beamjoy_communications.addHandler("sendCache", M.retrieveCache)
    beamjoy_communications_ui.addHandler("BJEscortArenaInfoRequest", M.pushArenaInfo)

    beamjoy_communications_ui.addHandler("BJEscortLeaderboardRequest", function(page, sort)
        beamjoy_communications.send("escortLeaderboardRequest", page, sort)
    end)
    beamjoy_communications.addHandler("escortLeaderboard", function(data)
        beamjoy_communications_ui.send("BJEscortLeaderboard", data or {})
    end)

    beamjoy_communications_ui.addHandler("BJEscortLegacyImportPreviewRequest", M.requestLegacyImportPreview)
    beamjoy_communications_ui.addHandler("BJEscortLegacyImportConfirm", M.confirmLegacyImport)
    beamjoy_communications.addHandler("escortLegacyImportPreviewResult", M.onLegacyImportPreviewResult)
    beamjoy_communications.addHandler("escortLegacyImportDone", M.onLegacyImportDone)
end

local function requestLegacyImportPreview()
    beamjoy_communications.send("escortLegacyImportPreview")
end

local function onLegacyImportPreviewResult(results)
    beamjoy_communications_ui.send("BJEscortLegacyImportPreview", results or {})
end

local function confirmLegacyImport()
    beamjoy_communications.send("escortLegacyImportConfirm")
end

local function onLegacyImportDone(imported, failed)
    if failed and failed > 0 then
        toast.warn(string.format("Escort import : %d map(s) imported, %d failed (see server console)",
            imported or 0, failed), nil, 8)
    else
        toast.warn(string.format("Escort import : %d map(s) imported", imported or 0), nil, 6)
    end
end

---@param a BJEscortArena
---@return string
local function describe(a)
    return string.var(beamjoy_lang.translate("beamjoy.bigmap.escortDescription"),
        { #(a.deliverySpawns or {}), #(a.interceptionSpawns or {}) })
end

--- Where the arena's Big Map pin sits. A route finish wins when the arena is in route mode (that
--- point is what the round is about) : the arena's own first finish gate, else the legacy finishPos.
--- Otherwise the first delivery spawn, i.e. the cargo's own start. nil when neither is available.
--- The second return is the quick-travel heading, which only spawns / gates carry.
---@param a BJEscortArena
---@return {x: number, y: number, z: number}? pos, {x: number, y: number, z: number}? dir
local function pinOf(a)
    if a.defaults and a.defaults.winCondition == "route" then
        local gate = a.finishGates and a.finishGates[1]
        if gate and gate.pos then return gate.pos, gate.dir end
        if a.finishPos then return a.finishPos, nil end
    end
    local spawn = (a.deliverySpawns or {})[1]
    if spawn and spawn.pos then return spawn.pos, spawn.dir end
    return nil
end

--- coalesced rebuild of every Big Map POI (bigmap.lua's updatePOIs), the same helper derby.lua /
--- stations.lua use after their own data changes
local function refreshPOIs()
    if bigmap and bigmap.updatePOIs then
        bigmap.updatePOIs()
    elseif extensions.gameplay_rawPois then
        extensions.gameplay_rawPois.clear()
    end
end

--- a single Big Map pin in the BeamJoy section's "Escort arenas" group, at the arena's finish
--- (route) or first delivery spawn ; quick travel puts the car there. Escort has one arena per map
--- (M.data, unlike derby's list), and nothing is pinned while it is disabled.
---@param POIS table<string, table>
local function onBJRequestBigmapPOIs(POIS)
    local a = M.data
    if not a or a.enabled ~= true then return end
    local pos, dir = pinOf(a)
    if not pos then return end
    local p = vec3(pos.x, pos.y, pos.z)
    POIS.bjEscortArena = {
        name = beamjoy_lang.translate("beamjoy.window.main.tabs.escort.title"),
        description = describe(a),
        icon = M.CARD_ICON,
        mapIcon = M.MARKER_ICON,
        groupType = "other",
        customGroupTags = { "bjEscortArenas" },
        pos = p,
        canQuickTravel = true,
        quickTravelPos = p,
        quickTravelRot = dir,
    }
end

--- trimmed {enabled, defaults, spawn counts} summary for the start panel, same reasoning as
--- hunter.lua's own pushArenaInfo (full geometry only ever needed by the in-world editor)
local function pushArenaInfo()
    beamjoy_communications_ui.send("BJEscortArenaInfo", {
        enabled = M.data ~= nil and M.data.enabled == true,
        defaults = M.data and M.data.defaults or {},
        deliverySpawnCount = M.data and #(M.data.deliverySpawns or {}) or 0,
        interceptionSpawnCount = M.data and #(M.data.interceptionSpawns or {}) or 0,
        raceId = M.data and M.data.raceId or nil,
        raceName = M.route and M.route.name or nil,
    })
end

---@param caches table
local function retrieveCache(caches)
    -- "sendCache" also arrives as partial tables from every other service (environment, players,
    -- groups, permissions, ...) without the escort keys. Only touch a mirror when its key is
    -- actually present, otherwise a partial packet would wipe the arena/route to nil — the same
    -- guard hunter.lua / infected.lua / races.lua already use.
    local changed = false
    if caches.escortArena ~= nil then
        M.data = caches.escortArena
        changed = true
    end
    if caches.escortRoute ~= nil then
        M.route = caches.escortRoute
        changed = true
    end
    if changed then
        extensions.hook("onBJEscortArenaChanged")
        pushArenaInfo()
        refreshPOIs()
    end
end

M.onInit = onInit
M.retrieveCache = retrieveCache
M.onBJRequestBigmapPOIs = onBJRequestBigmapPOIs
M.pushArenaInfo = pushArenaInfo
M.requestLegacyImportPreview = requestLegacyImportPreview
M.onLegacyImportPreviewResult = onLegacyImportPreviewResult
M.confirmLegacyImport = confirmLegacyImport
M.onLegacyImportDone = onLegacyImportDone

return M
