local path = (arg[0]:match("^(.*)[/\\]") or "tests") .. "/../BeamJoyClient/lua/ge/extensions/beamjoy/"
beamjoy_avalanchePropGhost = dofile(path .. "avalanchePropGhost.lua")
local pool = dofile(path .. "avalanchePropPool.lua")

local now, live, registry = 0, {}, {}
GetCurrentTimeMillis = function() return now end
be = { getObjectByID = function(_, vid) return live[vid] end }
beamjoy_vehicles = {
    TYPES = { PROP = "PROP" },
    getVehicle = function(vid) return registry[vid] end,
}

local vid = 12
local function newObject()
    local object = { jbeam = "rocks", deletes = 0 }
    function object:delete()
        self.deletes = self.deletes + 1
        live[vid] = nil
    end
    live[vid] = object
    return object
end

local function retire(object)
    local record = { propsReady = true, props = { { vid = vid, object = object, model = "rocks" } } }
    pool.retire(record)
    assert(not record.propsReady and #record.props == 0, "teardown revokes active ownership")
    assert(not pool.pollRetiredProps(record), "unregistered object keeps cleanup pending")
    return record
end

local original = newObject()
local record = retire(original)
now = 250
registry[vid] = { type = "PROP", isLocal = true, ownerID = 7, veh = original, serverVID = "7-2" }
assert(pool.pollRetiredProps(record) and original.deletes == 1 and not live[vid],
    "a late spawn echo permits deletion of the exact retired object")
assert(pool.pollRetiredProps(record) and original.deletes == 1, "cleanup polls are idempotent")

registry[vid] = nil
original = newObject()
record = retire(original)
local replacement = newObject()
now = 500
registry[vid] = { type = "PROP", isLocal = true, ownerID = 7, veh = original, serverVID = "7-2" }
assert(pool.pollRetiredProps(record) and original.deletes == 0
    and replacement.deletes == 0 and live[vid] == replacement,
    "a stale echo must not delete the new object occupying the same VID")
print("PASS late spawn echo and recycled VID during Avalanche teardown")
