local M = {}

local function finiteNumber(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end
local function usableVehicleID(value)
    return finiteNumber(value) and value >= 0 and value % 1 == 0
end

function M.clearPropGhostProtection(vid)
    if type(async) == "table" and type(async.removeTask) == "function" then
        async.removeTask("ghostRespawnProtect-" .. vid)
        async.removeTask("ghostRespawnProtectForce-" .. vid)
    end
    if beamjoy_vehicles and type(beamjoy_vehicles.setGhostReason) == "function" then
        for _, reason in ipairs({ "respawn", "zone", "nonRacer", "collisionsDisabled" }) do
            beamjoy_vehicles.setGhostReason(vid, reason, false, true)
        end
    end
end

function M.stopAvalanchePropGhost(entry)
    if not entry or not usableVehicleID(entry.vid) then return end
    if type(async) == "table" and type(async.removeTask) == "function" then
        async.removeTask("avalanchePropGhost-" .. entry.vid)
    end
    if beamjoy_vehicles and type(beamjoy_vehicles.setGhostReason) == "function" then
        beamjoy_vehicles.setGhostReason(entry.vid, "avalancheProp", false, true)
    end
end

function M.startAvalanchePropGhost(entry, seconds)
    if not finiteNumber(seconds) or seconds <= 0
        or type(async) ~= "table" or type(async.delayTask) ~= "function"
        or not beamjoy_vehicles or type(beamjoy_vehicles.setGhostReason) ~= "function" then
        M.stopAvalanchePropGhost(entry)
        return
    end
    if type(async.removeTask) == "function" then
        async.removeTask("avalanchePropGhost-" .. entry.vid)
    end
    beamjoy_vehicles.setGhostReason(entry.vid, "avalancheProp", true)
    async.delayTask(function()
        local ok, live = pcall(function() return be:getObjectByID(entry.vid) end)
        if ok and live == entry.object then M.stopAvalanchePropGhost(entry) end
    end, seconds * 1000, "avalanchePropGhost-" .. entry.vid)
end

return M
