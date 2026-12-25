local M = { dependencies = { "utils_activityBounds" } }

local slotOffsets = { 0, 2600 }
-- Match the Runner's bounded wait for BeamMP's spawn echo before deleting props.
local PROP_DRAIN_SECONDS = 5

function M.new(cleanupState)
    local arenas = {}
    local drainingSlots = {}

    function arenas.isDraining(slot)
        local releaseAt = drainingSlots[slot]
        return cleanupState.holdsSlot(slot) or (releaseAt ~= nil and os.time() < releaseAt)
    end

    function arenas.beginDrain(session)
        if session.round and session.drainingRound ~= session.round then
            session.drainingRound = session.round
            drainingSlots[session.slot] = os.time() + PROP_DRAIN_SECONDS
        end
    end

    local function slotBounds(slot)
        local x = slotOffsets[slot]
        -- Cover both bundled splines and reset volumes, including the wide lower triggers.
        return { minX = x - 1000, maxX = x + 1400, minY = -1300, maxY = 1400, minZ = 200, maxZ = 900 }
    end

    function arenas.reserve(sessions)
        for slot in ipairs(slotOffsets) do
            local occupied = false
            for _, session in pairs(sessions) do
                if session.slot == slot then occupied = true; break end
            end
            local bounds = slotBounds(slot)
            if not occupied and not arenas.isDraining(slot) and (not services_footballGrid or not services_footballGrid.conflictsWithArenaBounds
                or not services_footballGrid.conflictsWithArenaBounds(bounds)) then return slot end
        end
    end

    function arenas.conflicts(sessions, bounds)
        for _, session in pairs(sessions) do
            if utils_activityBounds.overlaps(bounds, slotBounds(session.slot)) then return true end
        end
        for slot in ipairs(slotOffsets) do
            if arenas.isDraining(slot) and utils_activityBounds.overlaps(bounds, slotBounds(slot)) then return true end
        end
        return false
    end

    function arenas.offset(slot)
        return slotOffsets[slot]
    end

    function arenas.clear()
        drainingSlots = {}
    end

    return arenas
end

return M
