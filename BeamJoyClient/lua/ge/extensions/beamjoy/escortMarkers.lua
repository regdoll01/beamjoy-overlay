-- === FILE: BeamJoyClient/lua/ge/extensions/beamjoy/escortMarkers.lua ===
--- In-world markers for an active Escort round, mirroring raceMarkers.lua / hunterMarkers.lua's
--- own render-on-change pattern (shape.reset() + rebuild the whole buffer only when the
--- underlying signature actually changed, never per-frame draw calls).
---
--- Visual elements :
---   * CARGO beacon  : moving red column + sphere + player display-name label, tracking the
---                     cargo's own live vehicle position. Visible to every non-cargo participant
---                     (delivery escorts need to protect it, interception needs to catch it);
---                     hidden on the cargo's own client (redundant — their HUD already says who
---                     they are) and on a pure spectator's client (no team, nothing to do with it).
---   * FINISH beacon : route mode only. Green column + cap + "Finish" label on the arena's own
---                     `session.finish` point (pos + radius, resolved server-side from the arena's
---                     finish gate list, or a legacy finish point / race gate). No per-gate frames:
---                     escort has no checkpoint sequence, the cargo's only objective is that point.
---                     Hidden for the interception team - reaching it is the delivery's objective,
---                     not theirs (see shouldDrawFinish).
---
--- "Timed" mode ("Chase Clock") has no finish at all, so the cargo is the only thing worth marking
--- in-world there. The cargo is PUBLIC information — the server already ships it to every
--- participant and spectator by design, so no per-recipient filtering is needed.
---
--- 2.0 port : registered as its own module (main.lua), same as raceMarkers / hunterMarkers. The
--- shape.lua primitives it uses (addCylinder / addSphere / addText / reset) are unchanged in 2.0.

local M = {
    dependencies = { "shape", "beamjoy_vehicles", "beamjoy_escort", "beamjoy_escortRunner" },

    visible = false,
    ---@type string? signature of the last successful render, see computeRenderSignature. A
    ---matching signature short-circuits the whole shape.reset()+rebuild — the one deliberate
    ---exception being an active cargo beacon, which tracks a live position and therefore must
    ---redraw even when the signature (which excludes that position on purpose) hasn't changed.
    lastSignature = nil,
}

-- CARGO beacon: red, bright. Follows the cargo vehicle live, with its display name on top.
local CARGO_COLUMN_COLOR, CARGO_CAP_COLOR, CARGO_TEXT_COLOR, CARGO_TEXT_BG_COLOR
local CARGO_COLUMN_HEIGHT = 40
local CARGO_COLUMN_RADIUS = 0.8

-- FINISH beacon: green column + cap + label above the arena's finish point.
local FINISH_COLUMN_COLOR, FINISH_CAP_COLOR, FINISH_TEXT_COLOR, FINISH_TEXT_BG_COLOR
local FINISH_COLUMN_HEIGHT = 40
local FINISH_COLUMN_RADIUS = 1.2
local FINISH_CAP_RADIUS = 3

local function onInit()
    -- BJColor() is only ever called from inside functions elsewhere in this codebase (never at
    -- file top-level), since it's a "game util" global not guaranteed initialized yet while
    -- extensions are still being loaded — same reasoning hunterMarkers.lua's own onInit gives.
    CARGO_COLUMN_COLOR = BJColor(1, .15, .15, .55)
    CARGO_CAP_COLOR = BJColor(1, .15, .15, .95)
    CARGO_TEXT_COLOR = BJColor(1, 1, 1, .95)
    CARGO_TEXT_BG_COLOR = BJColor(0, 0, 0, .5)

    FINISH_COLUMN_COLOR = BJColor(.1, 1, .3, .55)
    FINISH_CAP_COLOR = BJColor(.1, 1, .3, .95)
    FINISH_TEXT_COLOR = BJColor(1, 1, 1, .95)
    FINISH_TEXT_BG_COLOR = BJColor(0, 0, 0, .5)
end

--- The session relevant to marker rendering: the player's OWN session if any, else the one
--- they're currently spectating. Both are plain public fields on escortRunner already.
---@return BJEscortSession?
local function activeSession()
    return beamjoy_escortRunner.session or beamjoy_escortRunner.spectatingSession
end

--- Whether THIS client should draw the moving cargo beacon right now. False for the cargo's own
--- client (they already know who they are — the HUD says so, and a beacon over their own head is
--- just visual noise) and false for a pure spectator (not on the roster, no team). True for
--- anyone else on the participant list: delivery escorts track the cargo to protect it,
--- interception tracks it to catch it.
---@param session BJEscortSession
---@return boolean
local function shouldDrawCargoMarker(session)
    local selfName = MPConfig.getNickname()
    local selfParticipant = table.find(session.participants, function(p) return p.playerName == selfName end)
    if not selfParticipant then return false end
    if selfParticipant.isCargo then return false end
    return true
end

---@param session BJEscortSession
---@return BJEscortParticipant? cargo
local function findCargo(session)
    return table.find(session.participants, function(p) return p.isCargo end)
end

--- Spectators and delivery may see the finish; the interception team may not (it's the delivery's
--- objective, not theirs). Returns true unless the local player is an interception participant.
---@param session BJEscortSession
---@return boolean
local function shouldDrawFinish(session)
    local selfName = MPConfig.getNickname()
    local p = table.find(session.participants, function(pp) return pp.playerName == selfName end)
    if p and p.team == "interception" then return false end
    return true
end

--- Cheap key summarizing everything render() reads EXCEPT the cargo's live position, so a
--- redundant refresh hook (same round shape, just a re-fire) skips the full shape.reset()+rebuild.
--- The live position is deliberately excluded: a moving target should re-draw on every refresh,
--- not be frozen out by a "signature unchanged" short-circuit.
--- The finish point is included (its coordinates) so switching the arena to another finish point
--- mid-round, or an edit landing between two sessions, actually re-renders. No checkpoint state
--- here: escort has no checkpoint sequence to tint.
---@param session BJEscortSession?
---@return string
local function computeRenderSignature(session)
    if not session or session.state ~= "ESCORT" then return "inactive" end
    local cargo = findCargo(session)
    local finish = session.finish
    return table.concat({
        session.id,
        session.state,
        tostring(finish and finish.pos and (finish.pos.x .. "," .. finish.pos.y .. "," .. finish.pos.z)
            or "nofinish"),
        cargo and tostring(cargo.playerID) or "nocargo",
        cargo and cargo.playerName or "",
        tostring(shouldDrawCargoMarker(session)),
        tostring(shouldDrawFinish(session)),
    }, "|")
end

--- Moving red beacon above the cargo's own vehicle, with the cargo's display name floating on
--- top so a delivery escort / interceptor can tell WHICH player it is at a glance, not just
--- where the beacon is. Skipped silently if the cargo's vehicle isn't replicated yet (a very
--- brief window right after role assignment).
---@param cargo BJEscortParticipant
local function drawCargoBeacon(cargo)
    local mpVeh = beamjoy_vehicles.vehicles:find(function(v) return v.ownerName == cargo.playerName end)
    if not mpVeh or not mpVeh.veh then return end
    local pos = beamjoy_vehicles.getVehiclePositionRotation(mpVeh.veh)
    if not pos then return end
    local base = pos + vec3(0, 0, 3)
    local top = base + vec3(0, 0, CARGO_COLUMN_HEIGHT)
    shape.addCylinder(base, top, CARGO_COLUMN_RADIUS, CARGO_COLUMN_COLOR)
    shape.addSphere(top, 2.5, CARGO_CAP_COLOR)
    local label = cargo.displayName or cargo.playerName
    shape.addText(label, top + vec3(0, 0, 3.5), CARGO_TEXT_COLOR, CARGO_TEXT_BG_COLOR)
end

--- Tall green column + cap + label on the arena's finish point, mirroring the cargo beacon's own
--- shape so the two read as the same visual language (one is what to reach, the other who to
--- protect).
---@param pos {x: number, y: number, z: number} session.finish.pos
local function drawFinishBeacon(pos)
    local base = vec3(pos.x, pos.y, pos.z) + vec3(0, 0, .5)
    local top = base + vec3(0, 0, FINISH_COLUMN_HEIGHT)
    shape.addCylinder(base, top, FINISH_COLUMN_RADIUS, FINISH_COLUMN_COLOR)
    shape.addSphere(top, FINISH_CAP_RADIUS, FINISH_CAP_COLOR)
    shape.addText("Finish", top + vec3(0, 0, 4), FINISH_TEXT_COLOR, FINISH_TEXT_BG_COLOR)
end

local function render()
    local session = activeSession()
    local signature = computeRenderSignature(session)

    if signature == M.lastSignature then
        -- Signature unchanged: the only reason to still rebuild is a live cargo beacon, which
        -- moves independently of the signature.
        if signature == "inactive" or not shouldDrawCargoMarker(session) then
            return
        end
    end
    M.lastSignature = signature

    shape.reset()
    M.visible = false

    if not session or session.state ~= "ESCORT" then return end

    -- route mode : finish beacon only, no per-gate frames. Drawn for the cargo, delivery escorts and
    -- spectators — the finish is public information for them. Hidden for the interception team: the
    -- finish is the delivery's objective, not theirs (see shouldDrawFinish).
    if session.finish and session.finish.pos and shouldDrawFinish(session) then
        drawFinishBeacon(session.finish.pos)
    end

    if shouldDrawCargoMarker(session) then
        local cargo = findCargo(session)
        if cargo then
            drawCargoBeacon(cargo)
        end
    end

    M.visible = true
end

local function hide()
    shape.reset()
    M.visible = false
    M.lastSignature = nil
end

M.onInit = onInit
M.render = render
M.hide = hide

--- Refresh hooks, fired by escortRunner's own onSessionUpdate / onSpectateUpdate / etc. (see the
--- one-line additions listed in the chat message accompanying this file). computeRenderSignature
--- short-circuits the rebuild when nothing that matters to markers changed — the one deliberate
--- exception being the live cargo beacon, which the signature intentionally excludes.
M.onBJScenarioChanged = render
M.onBJEscortMarkersRefresh = render

return M
