-- SPDX-License-Identifier: GPL-3.0-only
-- registerVehicle() must survive its vehicle being deleted while its job sleeps.
local scriptPath = debug.getinfo(1, "S").source:sub(2)
local testsDir = scriptPath:match("^(.*)[/\\][^/\\]+$") or "."
local listMethods = {}
function listMethods:find(predicate)
    for _, item in pairs(self) do
        if predicate(item) then return item end
    end
end
Table = function(list) return setmetatable(list or {}, { __index = listMethods }) end
AddPreloadedDependencies = function() end

local vehicles = dofile(testsDir .. "/../BeamJoyClient/lua/ge/extensions/beamjoy/vehicles.lua")
local registerVehicle
for index = 1, 100 do
    local name, value = debug.getupvalue(vehicles.onVehicleSpawned, index)
    if not name then break end
    if name == "registerVehicle" then registerVehicle = value end
end
assert(registerVehicle, "registerVehicle upvalue is reachable")

local VID = 77
local gameObjects, mpList = {}, {}
local sleeps, errors, onSleep = {}, {}, nil

-- A deleted engine object raises on any access, like the real one.
local function gameVehicle(jbeam)
    local state = { alive = true }
    local proxy = setmetatable({}, {
        __index = function(_, key)
            if not state.alive then
                error("Attempted to call a function on an object that no longer exists (" .. tostring(key) .. ")")
            end
            if key == "jbeam" then return jbeam end
        end,
    })
    return proxy, state
end

be = { getObjectByID = function(_, vid) return gameObjects[vid] end }
MPVehicleGE = { getVehicles = function() return mpList end }
beamjoy_players = { players = Table({}) } -- owner never resolves, so the 0.25 s loop keeps polling
core_jobsystem = {
    create = function(fn)
        local job = { sleep = function(seconds)
            sleeps[#sleeps + 1] = seconds
            assert(#sleeps < 20, "registerVehicle polled forever on a deleted vehicle")
            if onSleep then onSleep(#sleeps, seconds) end
        end }
        local ok, err = pcall(fn, job)
        if not ok then errors[#errors + 1] = err end
    end,
}

local function run(name, matchJbeam, hook)
    local veh, state = gameVehicle("pickup")
    gameObjects, sleeps, errors = { [VID] = veh }, {}, {}
    local mp = { gameVehicleID = VID, jbeam = matchJbeam and "pickup" or "other", ownerID = 5 }
    mpList = { mp }
    vehicles.vehicles[VID] = { stale = true }
    vehicles.forcedAiVids[VID] = true
    onSleep = function(index, seconds)
        hook({
            index = index, seconds = seconds,
            deleteObject = function() state.alive = false; gameObjects[VID] = nil end,
            deleteRecord = function() mp.isDeleted = true end,
            dropRecord = function() mpList = {} end,
            matchJbeam = function() mp.jbeam = "pickup" end,
        })
    end
    registerVehicle(VID, function() error("callback must not run for a deleted vehicle") end)
    assert(#errors == 0, name .. ": no error expected, got " .. tostring(errors[1]))
    assert(vehicles.vehicles[VID] == nil, name .. ": vehicles entry cleared")
    assert(vehicles.forcedAiVids[VID] == nil, name .. ": forcedAiVids entry cleared")
    print("PASS " .. name)
end

run("object deleted during the 10 ms loop", true, function(ctl)
    if ctl.index == 1 then ctl.deleteObject() end
end)
run("record deleted during the 10 ms loop", true, function(ctl)
    if ctl.index == 1 then ctl.deleteRecord() end
end)
run("object deleted while waiting for the jbeam to sync", false, function(ctl)
    if ctl.index == 1 then ctl.matchJbeam() end
    if ctl.index == 2 then ctl.deleteObject() end
end)
run("object deleted during the 250 ms loop", true, function(ctl)
    if ctl.seconds == 0.25 then ctl.deleteObject() end
end)
run("record deleted during the 250 ms loop", true, function(ctl)
    if ctl.seconds == 0.25 then ctl.deleteRecord() end
end)
run("record dropped during the 250 ms loop", true, function(ctl)
    if ctl.seconds == 0.25 then ctl.dropRecord() end
end)
print("vehicles register race regression PASS")
