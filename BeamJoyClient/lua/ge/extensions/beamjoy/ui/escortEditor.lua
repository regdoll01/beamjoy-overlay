--- In-world Escort arena editor. Thin host wrapper around the shared
--- `pointListEditor.lua` toolkit (same pattern as ui/hunterEditor.lua and
--- ui/infectedEditor.lua) for the three point lists : the two spawn lists
--- (delivery and interception) and the arena's own finish gates.
---
--- One arena per map : a pair of spawn lists, the gameplay `defaults` and,
--- in route mode (`defaults.winCondition == "route"`), one or more
--- `finishGates` — the arena's OWN finish points, the first of which is the
--- round's finish. The legacy single `finishPos` / `raceId`-derived finish
--- is still loaded and saved untouched (an old arena must not lose its
--- finish just by being opened here) but is no longer authored : new arenas
--- use `finishGates`, and the server resolves in that order.
---
--- Registered as a 5th slot in `activityEditor.lua`'s `editors` array.
---
--- 2.0 port : pointListEditor's API is unchanged (new/open/close/getLists/markDirty/
--- clearDirty/onInit/onBJClick), and `math.roundPosRotDirUp` + the `BJEditor*` message names
--- still match. The only registration change is in ui/activityEditor.lua (this module in the
--- editors list + onBJEscortArenaChanged forwarding).

local pointListEditor = require("ge/extensions/beamjoy/ui/pointListEditor")

---@class BJActivityEditorEscort: BJActivityEditor
local M = {
    enabled = false,
    ---@type integer? reference into the current map's races, only meaningful in route mode
    raceId = nil,
    ---@type {x: number, y: number, z: number}? LEGACY single finish point, only shown so an old
    ---arena can clear it ; new finish points are the `finishGates` list
    finishPos = nil,
    ---@type BJEscortDefaults
    defaults = {},
}
---@type BJActivityEditorCommon?
local parent

local listEditor = pointListEditor.new({
    lists = {
        {
            key = "deliverySpawns",
            labelKey = "beamjoy.window.config.tabs.escortArena.deliverySpawn",
            color = BJColor(1, .6, 0, .8),
            hasDir = true,
        },
        {
            key = "interceptionSpawns",
            labelKey = "beamjoy.window.config.tabs.escortArena.interceptionSpawn",
            color = BJColor(1, 0, 0, .8),
            hasDir = true,
        },
        {
            -- the arena's own finish points (route mode) : same {pos, dir} shape as the spawns. The
            -- FIRST one is the round's finish (escortGrid.lua's resolveFinish), so the list order is
            -- meaningful ; `min` is not set because timed arenas legitimately have none
            key = "finishGates",
            labelKey = "beamjoy.window.config.tabs.escortArena.finishGate",
            color = BJColor(0, .8, 1, .8),
            hasDir = true,
        },
    },
    events = {
        listsUpdate = "BJEditorEscortArenaListsUpdate",
        activeUpdate = "BJEditorEscortArenaActiveUpdate",
        select = "BJEditorEscortArenaSelect",
        create = "BJEditorEscortArenaCreate",
        delete = "BJEditorEscortArenaDelete",
        setToVehicle = "BJEditorEscortArenaSetToVehicle",
        teleportTo = "BJEditorEscortArenaTeleportTo",
        snapToGround = "BJEditorEscortArenaSnapToGround",
        snapMethod = "BJEditorEscortArenaSnapMethod",
        setSnapToGround = "BJEditorEscortArenaSetSnapToGround",
        setSnapMethod = "BJEditorEscortArenaSetSnapMethod",
        requestState = "BJEditorEscortArenaRequestState",
    },
    isActive = function() return parent ~= nil and parent.activeEditor == M end,
})

--- Pushes the non-point-list half of the arena to the config window. Split
--- from the point lists on purpose : the lists have their own high-frequency
--- updates (selection, gizmo drags), while these values only change when
--- the editor is opened, refreshed or edited through a form control.
local function pushMeta()
    beamjoy_communications_ui.send("BJEditorEscortArenaMetaUpdate", {
        enabled = M.enabled,
        defaults = M.defaults,
        raceId = M.raceId,
        -- legacy single finish point (nil unless the arena predates finishGates, or in timed mode)
        finishPos = M.finishPos,
        -- display label for the currently referenced race, resolved client-side from the same
        -- route cache escort.lua mirrors (nil in timed mode or when the race is gone)
        raceName = beamjoy_escort.route and beamjoy_escort.route.name or nil,
    })
end

--- (Re)loads enabled/defaults/raceId/finishPos + all three point lists from the
--- client's current arena mirror. Shared by onOpen (first mount) and
--- onArenaChanged (a save landing while this editor is already open, e.g.
--- from another admin or a legacy import).
local function refresh()
    local arena = beamjoy_escort.data or {}
    M.enabled = arena.enabled == true
    M.raceId = arena.raceId
    M.finishPos = arena.finishPos and
        { x = arena.finishPos.x, y = arena.finishPos.y, z = arena.finishPos.z } or nil
    M.defaults = table.clone(arena.defaults or {})
    listEditor.open({
        deliverySpawns = arena.deliverySpawns,
        interceptionSpawns = arena.interceptionSpawns,
        finishGates = arena.finishGates,
    })
    pushMeta()
end

local function onOpen()
    if not parent then return end
    if parent.activeEditor and parent.activeEditor ~= M then
        parent.activeEditor.onClose()
    end
    parent.activeEditor = M
    beamjoy_communications_ui.send("BJEditorChangeTool", gizmo.tool)
    refresh()
end

--- Fired via extensions.hook("onBJEscortArenaChanged") (see escort.lua's own
--- retrieveCache) whenever a fresh arena cache lands from the server, e.g.
--- right after a save for the current map. Only refreshes while this editor
--- is the one on screen ; this is a pure Lua-side re-open of the same data
--- (listEditor.open resets its own dirty flag, no Angular beamjoyNavGuard
--- round-trip involved), so there is no discard-changes prompt to dodge.
local function onArenaChanged()
    if not parent or parent.activeEditor ~= M then return end
    refresh()
end

---@param enabled boolean
local function onSetEnabled(enabled)
    if not parent or parent.activeEditor ~= M then return end
    M.enabled = enabled == true
    pushMeta()
    listEditor.markDirty()
end

---@param defaults BJEscortDefaults
local function onSetDefaults(defaults)
    if not parent or parent.activeEditor ~= M then return end
    M.defaults = defaults or {}
    pushMeta()
    listEditor.markDirty()
end

---@param raceId integer|string|nil optional race : only its start grid (route delivery spawns) and
---its name/preview are used now, never its finish gate unless the arena has neither finishGates nor
---a legacy finishPos
local function onSetRaceId(raceId)
    if not parent or parent.activeEditor ~= M then return end
    M.raceId = tonumber(raceId) or nil
    pushMeta()
    listEditor.markDirty()
end

--- Drops the LEGACY single finish point (an arena saved before `finishGates` existed). Such a point
--- still resolves a route finish server-side when no finish gate is placed, so the editor must let
--- an admin remove it after adding proper gates, otherwise the arena keeps a stale hidden finish.
local function onClearFinish()
    if not parent or parent.activeEditor ~= M then return end
    M.finishPos = nil
    pushMeta()
    listEditor.markDirty()
end

local function onSave()
    if not parent then return end
    local lists = listEditor.getLists()
    local payload = {
        enabled = M.enabled,
        raceId = M.raceId,
        -- legacy field, carried through untouched : nil for new arenas, still set for old ones
        finishPos = M.finishPos,
        deliverySpawns = table.map(lists.deliverySpawns, math.roundPosRotDirUp),
        interceptionSpawns = table.map(lists.interceptionSpawns, math.roundPosRotDirUp),
        -- the arena's own finish points, first one = the round's finish (server-side resolveFinish)
        finishGates = table.map(lists.finishGates, math.roundPosRotDirUp),
        defaults = M.defaults,
    }
    beamjoy_communications.send("escortArenaSave", payload)
    beamjoy_communications.addOneUseHandler("escortArenaSaved", function(status, err)
        if status then
            listEditor.clearDirty()
        else
            -- A rejected save leaves the server's last valid arena untouched.
            -- Re-pull it here so the editor does not keep showing the
            -- attempted (never committed) edit, same fix as hunterEditor.
            refresh()
            toast.error(err or "Failed to save data")
        end
    end, 5000)
end

---@param activityEditor BJActivityEditorCommon
local function onInit(activityEditor)
    parent = activityEditor
    listEditor.onInit()

    beamjoy_communications_ui.addHandler("BJEditorEscortArenaOpen", onOpen)
    beamjoy_communications_ui.addHandler("BJEditorEscortArenaClose", parent.onClose)
    beamjoy_communications_ui.addHandler("BJEditorEscortArenaSetEnabled", onSetEnabled)
    beamjoy_communications_ui.addHandler("BJEditorEscortArenaSetRaceId", onSetRaceId)
    beamjoy_communications_ui.addHandler("BJEditorEscortArenaClearFinish", onClearFinish)
    beamjoy_communications_ui.addHandler("BJEditorEscortArenaSetDefaults", onSetDefaults)
    beamjoy_communications_ui.addHandler("BJEditorEscortArenaSave", onSave)
end

local function onClose()
    if not parent then return end
    if parent.activeEditor == M then
        listEditor.close()
    end
end

M.onInit = onInit
M.onClose = onClose
-- per-frame host hook (activityEditor.onUpdate delegates here when present) : the shared list
-- editor's own props placement arming ; this editor has no props of its own yet
M.onUpdate = listEditor.onUpdate
M.onBJClick = listEditor.onBJClick
M.onBJEscortArenaChanged = onArenaChanged

return M
